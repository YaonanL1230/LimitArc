import CryptoKit
import Darwin
import Foundation

struct AntigravityQuotaSnapshot: Equatable, Sendable, Codable {
    static let source = "Current Antigravity CLI session"
    static let currentAccountID = "current"

    var accountID: String? = nil
    let groups: [AntigravityQuotaGroup]
    let fetchedAt: Date
    var subscriptionTier: String? = nil
    var profileID: String? = nil
    var loginRevision: String? = nil
    var cliIdentity: String? = nil
    var accountEmail: String? = nil

    var isUnlinked: Bool { loginRevision != nil && profileID == nil }

    func quotaAccountID(fallbackProfileID: String?) -> String {
        profileID ?? (isUnlinked ? nil : fallbackProfileID) ?? accountID ?? Self.currentAccountID
    }

    var hasQuotaReading: Bool {
        groups.contains { $0.buckets.contains { $0.remainingPercent != nil } }
    }

    mutating func retainAccountEmail(from previous: Self?) {
        guard accountEmail == nil, let previous, let email = previous.accountEmail,
              accountID == previous.accountID else { return }
        let previousIdentity = AntigravityQuotaCLI.identityHash(forEmail: email)
        if let cliIdentity {
            guard cliIdentity == previousIdentity else { return }
        } else {
            guard let revision = loginRevision, !revision.isEmpty, revision == previous.loginRevision,
                  profileID == nil || profileID == previous.profileID else { return }
        }
        accountEmail = email
        cliIdentity = previousIdentity
    }

    func hasEquivalentReading(to other: AntigravityQuotaSnapshot) -> Bool {
        guard abs(fetchedAt.timeIntervalSince(other.fetchedAt)) < 1.0,
              subscriptionTier == other.subscriptionTier,
              groups.count == other.groups.count else {
            return false
        }
        return zip(groups, other.groups).allSatisfy { lhs, rhs in
            guard lhs.id == rhs.id,
                  lhs.name == rhs.name,
                  lhs.description == rhs.description,
                  lhs.buckets.count == rhs.buckets.count else {
                return false
            }
            return zip(lhs.buckets, rhs.buckets).allSatisfy { lb, rb in
                let resetsMatch: Bool
                switch (lb.resetTime, rb.resetTime) {
                case (nil, nil): resetsMatch = true
                case let (l?, r?): resetsMatch = abs(l.timeIntervalSince(r)) < 1.0
                default: resetsMatch = false
                }
                return lb.id == rb.id
                    && lb.name == rb.name
                    && lb.window == rb.window
                    && lb.remainingFraction == rb.remainingFraction
                    && resetsMatch
            }
        }
    }
}

struct AntigravityQuotaRead: Sendable {
    let groups: [AntigravityQuotaGroup]
    var subscriptionTier: String? = nil
    var cliIdentity: String? = nil
    var accountEmail: String? = nil
}

struct AntigravityQuotaGroup: Identifiable, Equatable, Sendable, Codable {
    // The usage response identifies groups by name, with no separate group ID.
    struct ID: Hashable, Sendable, Codable {
        let name: String
        let occurrence: Int
    }

    let id: ID
    let name: String
    let description: String?
    let buckets: [AntigravityQuotaBucket]

    func primaryBucket(_ window: String) -> AntigravityQuotaBucket? {
        guard let key = AntigravityQuotaBucket.normalizedWindowKey(window) else { return nil }
        let matches = buckets.filter { $0.windowKey == key }
        let measured = matches.filter { $0.remainingPercent != nil }
        let candidates = measured.isEmpty ? matches : measured
        return candidates.first { $0.id.bucketID == "gemini-" + key || $0.id.bucketID == "3p-" + key }
            ?? candidates.first
    }

    var additionalBuckets: [AntigravityQuotaBucket] {
        buckets.filter { bucket in
            switch bucket.windowKey {
            case "5h", "weekly", "30d": return false
            default: return bucket.remainingPercent != nil
            }
        }
    }
}

struct AntigravityQuotaBucket: Identifiable, Equatable, Sendable, Codable {
    struct ID: Hashable, Sendable, Codable {
        let group: AntigravityQuotaGroup.ID
        let bucketID: String
        let occurrence: Int
    }

    let id: ID
    let name: String?
    let window: String?
    let remainingFraction: Double?
    let resetTime: Date?

    var remainingPercent: Double? {
        guard let remainingFraction, (0...1).contains(remainingFraction) else { return nil }
        return remainingFraction * 100
    }

    fileprivate static func normalizedWindowKey(_ window: String?) -> String? {
        guard let key = window?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !key.isEmpty else { return nil }
        switch key {
        case "5h", "5 hours", "5-hour": return "5h"
        case "7d", "7 days", "7-day", "weekly": return "weekly"
        case "30d", "30 days", "30-day": return "30d"
        default: return key
        }
    }

    var windowKey: String? { Self.normalizedWindowKey(window) }

    var windowTitle: String {
        switch windowKey {
        case "daily": return "每天"
        case "monthly": return "每月"
        default:
            for label in [window, name].compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
            where !label.isEmpty {
                return label
            }
            return id.bucketID
        }
    }

    func estimatedReset(fetchedAt: Date, now: Date) -> Bool {
        guard windowKey == "5h", let resetTime else { return false }
        return fetchedAt < resetTime && resetTime <= now
            && now.timeIntervalSince(fetchedAt) < 5 * 60 * 60
    }

    func displayedPercent(fetchedAt: Date, now: Date) -> Double? {
        estimatedReset(fetchedAt: fetchedAt, now: now) ? 100 : remainingPercent
    }
}

enum AntigravityQuotaError: Error, Equatable, Sendable {
    case executableUnavailable
    case unsupportedVersion
    case authenticationRequired
    case timedOut
    case commandFailed
    case invalidResponse
    case accessDenied
    case providerRestricted
    case rateLimited
    case requestInProgress
    case protectionUnavailable
    case outputLimitExceeded
    case processIO
}

struct AntigravityRequestGuard: Sendable {
    static let relativeDirectory = ".local/state/antigravity-restrictions"
    static let rateLimitCooldown: TimeInterval = 30 * 60

    let directory: URL
    let accountID: String
    var allowsRecovery = true
    var resolveActive: (@Sendable () throws -> AntigravityRequestGuard)?

    func resolved() throws -> Self { try resolveActive?() ?? self }

    static func lockActiveSession(root: URL) throws -> Int32 {
        try lockFile(root.appendingPathComponent(relativeDirectory).appendingPathComponent("active-session.lock"))
    }

    private static func lockFile(_ file: URL) throws -> Int32 {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw AntigravityQuotaError.protectionUnavailable }
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AntigravityQuotaError.protectionUnavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? AntigravityQuotaError.requestInProgress : .protectionUnavailable
        }
        return fd
    }

    private var marker: URL {
        directory.appendingPathComponent(antigravityHexFilename(for: accountID))
            .deletingPathExtension().appendingPathExtension("lock")
    }

    private var rateLimitFile: URL { marker.deletingPathExtension().appendingPathExtension("retry-at") }

    private func applies(_ file: URL, since date: Date?) throws -> Bool {
        guard let date else { return true }
        let values = try file.resourceValues(forKeys: [.contentModificationDateKey])
        return (values.contentModificationDate ?? .distantFuture) >= date
    }

    func hasProtection(since date: Date? = nil) throws -> Bool {
        if try isRestricted(), try applies(marker, since: date) { return true }
        if let until = try rateLimitUntil(), until > Date() { return try applies(rateLimitFile, since: date) }
        return false
    }

    // The caller holds active-session.lock. Keep the original markers until the registry
    // commit succeeds, so a failed enrollment, switch or removal still protects the live login.
    func transferringProtection<T>(to target: Self, since date: Date? = nil, perform: () throws -> T) throws -> T {
        guard accountID != target.accountID else { return try perform() }
        guard try hasProtection(since: date) else { return try perform() }
        let sourceFD = try Self.lockFile(marker)
        defer { close(sourceFD) }
        let targetFD = try Self.lockFile(target.marker)
        defer { close(targetFD) }

        let restricted = try isRestricted() && applies(marker, since: date)
        let targetWasRestricted = try target.isRestricted()
        var setTargetRestricted = false
        if restricted, !targetWasRestricted {
            try Self.setRestricted(true, fd: targetFD)
            setTargetRestricted = true
        }
        var copiedDeadline = false
        var previousTargetRateLimit: Data?
        var wroteTargetRateLimit = false
        if let until = try rateLimitUntil(), until > Date(), try applies(rateLimitFile, since: date) {
            if until > (try target.rateLimitUntil() ?? .distantPast) {
                previousTargetRateLimit = try? Data(contentsOf: target.rateLimitFile)
                do {
                    try writePrivateAntigravityFile(Data(String(until.timeIntervalSince1970).utf8), to: target.rateLimitFile)
                    wroteTargetRateLimit = true
                } catch {
                    if setTargetRestricted { try? Self.setRestricted(false, fd: targetFD) }
                    throw error
                }
            }
            copiedDeadline = true
        }

        let result: T
        do {
            result = try perform()
        } catch {
            if setTargetRestricted { try? Self.setRestricted(false, fd: targetFD) }
            if wroteTargetRateLimit {
                if let previousTargetRateLimit {
                    try? writePrivateAntigravityFile(previousTargetRateLimit, to: target.rateLimitFile)
                } else {
                    try? FileManager.default.removeItem(at: target.rateLimitFile)
                }
            }
            throw error
        }
        do {
            if restricted { try Self.setRestricted(false, fd: sourceFD) }
            if copiedDeadline { try FileManager.default.removeItem(at: rateLimitFile) }
        } catch {
            // The account commit has succeeded. Any remaining source marker continues to block.
            NSLog("LimitArc retained a duplicate Antigravity protection marker after migration")
        }
        return result
    }

    func rateLimitUntil() throws -> Date? {
        if let resolveActive { return try resolveActive().rateLimitUntil() }
        do {
            // The Python scheduler reads the same Unix timestamp.
            let value = try String(contentsOf: rateLimitFile, encoding: .utf8)
            guard let seconds = TimeInterval(value), seconds.isFinite else {
                throw AntigravityQuotaError.protectionUnavailable
            }
            return Date(timeIntervalSince1970: seconds)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw AntigravityQuotaError.protectionUnavailable
        }
    }

    func isRestricted() throws -> Bool {
        if let resolveActive { return try resolveActive().isRestricted() }
        var info = stat()
        if lstat(marker.path, &info) == 0 { return try Self.isRestricted(info) }
        if errno == ENOENT { return false }
        throw AntigravityQuotaError.protectionUnavailable
    }

    private static func isRestricted(_ info: stat) throws -> Bool {
        guard info.st_mode & S_IFMT == S_IFREG else { throw AntigravityQuotaError.protectionUnavailable }
        return info.st_size != 0
    }

    // This file holds the cross-process mutex and the persistent flag. Its size
    // is zero until refused. We can set the flag on the already open descriptor.
    func perform<T: Sendable>(recovery: Bool = false, isolation: isolated (any Actor)? = #isolation,
                    requestError: (T) -> AntigravityQuotaError? = { _ in nil },
                    _ operation: () async throws -> T) async throws -> T {
        if let resolveActive {
            let session = try Self.lockFile(directory.appendingPathComponent("active-session.lock"))
            defer { close(session) }
            let live = try resolveActive()
            return try await live.perform(recovery: recovery, isolation: isolation, requestError: requestError, operation)
        }
        let mayRecover = recovery && allowsRecovery
        if !mayRecover, try isRestricted() { throw AntigravityQuotaError.providerRestricted }
        try checkRateLimit()
        let fd = try Self.lockFile(marker)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AntigravityQuotaError.protectionUnavailable }
        let restricted = try Self.isRestricted(info)
        if restricted && !mayRecover { throw AntigravityQuotaError.providerRestricted }
        try checkRateLimit()
        try Task.checkCancellation()
        let value: T
        do {
            value = try await operation()
        } catch {
            try record(error as? AntigravityQuotaError, restricted: restricted, fd: fd)
            throw error
        }
        if let error = requestError(value) {
            try record(error, restricted: restricted, fd: fd)
        } else if recovery && restricted {
            try Self.setRestricted(false, fd: fd)
        }
        return value
    }

    private func checkRateLimit() throws {
        if let until = try rateLimitUntil(), until > Date() { throw AntigravityQuotaError.rateLimited }
    }

    private func record(_ error: AntigravityQuotaError?, restricted: Bool, fd: Int32) throws {
        if error == .providerRestricted && !restricted {
            try Self.setRestricted(true, fd: fd)
        }
        if error == .rateLimited {
            let until = Date().addingTimeInterval(Self.rateLimitCooldown).timeIntervalSince1970
            do { try writePrivateAntigravityFile(Data(String(until).utf8), to: rateLimitFile) }
            catch { throw AntigravityQuotaError.protectionUnavailable }
        }
    }

    private static func setRestricted(_ restricted: Bool, fd: Int32) throws {
        // The modification time records when the flag changed. No diagnostics or credentials are persisted.
        guard ftruncate(fd, restricted ? 1 : 0) == 0, fsync(fd) == 0 else {
            throw AntigravityQuotaError.protectionUnavailable
        }
    }

    static func refusal(in data: Data, statusCode: Int? = nil) -> Bool {
        if let statusCode, statusCode != 403 { return false }
        let text = String(decoding: data, as: UTF8.self)
        if statusCode == nil,
           text.range(of: #"\b403\b"#, options: .regularExpression) == nil { return false }
        return text.range(of: #"(?<![A-Za-z0-9])(?:TOS[_ -]VIOLATION|PERMISSION[_ -]DENIED|disabled)(?![A-Za-z0-9])"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func diagnosticError(in data: Data) -> AntigravityQuotaError? {
        if refusal(in: data) { return .providerRestricted }
        let text = String(decoding: data, as: UTF8.self)
        let pattern = #"\b(?:HTTP(?:/\d+(?:\.\d+)?)?\s*:?\s*429|429\D{0,4}Too Many Requests|(?:status(?:_code|Code)?|code)"?\s*[:=]\s*"?429|RESOURCE_EXHAUSTED|too many requests|rate[ _-]?limit(?:ed|[ _-](?:exceeded|reached|hit|error))?)\b"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil ? .rateLimited : nil
    }
}

struct AntigravityQuotaState: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case idle, loading, success, stale, authenticationRequired, cliUnavailable, failed
    }

    let status: Status
    let snapshot: AntigravityQuotaSnapshot?
    let isStale: Bool
    let lastError: AntigravityQuotaError?
    let retryAt: Date?

    /// Keeps displaying the cached snapshot when the installed CLI is simply
    /// older than the minimum required version (`agy >= 1.5.22`) so the user
    /// sees cached data alongside an upgrade prompt instead of a blank card.
    var showsCachedSnapshot: Bool {
        guard snapshot != nil else { return false }
        if status == .authenticationRequired { return false }
        if status == .cliUnavailable && lastError != .unsupportedVersion { return false }
        return true
    }

    var usableSnapshot: AntigravityQuotaSnapshot? {
        showsCachedSnapshot ? snapshot : nil
    }
}

struct AntigravityQuotaCache {
    let url: URL

    func load() -> AntigravityQuotaSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: data)
    }

    func save(_ snapshot: AntigravityQuotaSnapshot) throws {
        try writePrivateAntigravityFile(JSONEncoder().encode(snapshot), to: url)
    }
}

func antigravityHexFilename(for id: String) -> String {
    Data(id.utf8).map { String(format: "%02x", $0) }.joined() + ".json"
}

func antigravityQuotaCacheURL(root: URL, accountID: String) -> URL {
    root.appendingPathComponent(".local/antigravity-quota").appendingPathComponent(antigravityHexFilename(for: accountID))
}

private final class AntigravityISO8601Parser: @unchecked Sendable {
    static let shared = AntigravityISO8601Parser()
    private let lock = NSLock()
    private let whole = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    func parse(_ raw: String) -> Date? {
        lock.withLock {
            fractional.date(from: raw) ?? whole.date(from: raw)
        }
    }
}

func parseAntigravityISO8601(_ raw: String) -> Date? {
    AntigravityISO8601Parser.shared.parse(raw)
}

func writePrivateAntigravityFile(_ data: Data, to url: URL) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    // Stage on the same volume with mode 0600, including on the first write.
    var path = Array(directory.appendingPathComponent(".limitArc-agy.XXXXXX").path.utf8CString)
    let fd = mkstemp(&path)
    guard fd >= 0 else { throw AntigravityQuotaError.processIO }
    defer { unlink(path) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try file.write(contentsOf: data)
    try file.close()
    guard rename(path, url.path) == 0 else { throw AntigravityQuotaError.processIO }
}

actor GoogleAntigravityQuotaProvider {
    static let defaultAutoRefreshInterval: TimeInterval = 15 * 60
    static let autoBackoffIntervals: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60, 120 * 60]

    private enum ObservedLoginRevision: Equatable {
        case unavailable
        case missing
        case value(String)
    }

    private let cli: AntigravityQuotaCLI
    private let customReader: (@Sendable () async throws -> AntigravityQuotaRead)?
    private var accountID: String?
    private var profileID: String?
    private let now: @Sendable () -> Date
    private let autoRefreshInterval: TimeInterval
    private let disk: AntigravityQuotaCache?
    private let profileCacheDirectory: URL?
    private let loginRevision: (@Sendable () -> String?)?
    private var verifiedLoginRevision: String?
    private let trackCLIIdentity: Bool
    private var verifiedCLIIdentity: String?
    private var requestGuard: AntigravityRequestGuard?
    private var isUnlinked = false
    nonisolated let initialState: AntigravityQuotaState
    private var cached: AntigravityQuotaSnapshot?
    private var lastError: AntigravityQuotaError?
    private var rateLimitDeadline: Date?
    private var autoRetryAt: Date?
    private var automaticPollAnchor: Date?
    private var consecutiveTransientFailures = 0
    private var authFailureRevision: ObservedLoginRevision?
    private var cliFailureFingerprint: AntigravityQuotaCLI.BinaryFingerprint?
    private var cliUnavailablePaused = false
    private var lastManualAttempt: Date?
    private var verifiedCLI: (fingerprint: AntigravityQuotaCLI.BinaryFingerprint, until: Date)?
    private var refreshTask: Task<AntigravityQuotaState, Never>?
    private var refreshTaskID: UUID?
    private var refreshWaiters: Set<UUID> = []
    private var contextGeneration: UInt64 = 0

    init(executableURL: URL? = nil, cacheURL: URL? = nil, timeout: Duration = .seconds(25),
         accountID: String? = nil, profileID: String? = nil,
         savedQuota: AntigravityQuotaSnapshot? = nil, profileCacheDirectory: URL? = nil,
         loginRevision: (@Sendable () -> String?)? = nil, verifiedLoginRevision: String? = nil,
         trackCLIIdentity: Bool = false,
         reader: (@Sendable () async throws -> AntigravityQuotaRead)? = nil,
         requestGuard: AntigravityRequestGuard? = nil,
         autoRefreshInterval: TimeInterval = GoogleAntigravityQuotaProvider.defaultAutoRefreshInterval,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.accountID = accountID
        self.profileID = profileID
        self.profileCacheDirectory = profileCacheDirectory
        self.loginRevision = loginRevision
        self.verifiedLoginRevision = verifiedLoginRevision
        self.trackCLIIdentity = trackCLIIdentity
        self.requestGuard = requestGuard
        self.cli = AntigravityQuotaCLI(executableURL: executableURL, timeout: timeout)
        self.customReader = reader
        self.autoRefreshInterval = autoRefreshInterval
        self.now = now
        disk = cacheURL.map(AntigravityQuotaCache.init)
        var restored = savedQuota
        restored?.accountID = accountID
        let diskSnapshot = disk?.load().flatMap {
            Self.diskSnapshotForContext($0, accountID: accountID, profileID: profileID,
                                        loginRevision: loginRevision, verifiedLoginRevision: verifiedLoginRevision,
                                        verifiedCLIIdentity: savedQuota?.profileID == profileID ? savedQuota?.cliIdentity : nil)
        }
        var snapshot = if let diskSnapshot, diskSnapshot.fetchedAt >= (restored?.fetchedAt ?? .distantPast) {
            diskSnapshot
        } else { restored }
        snapshot?.retainAccountEmail(from: restored)
        if loginRevision != nil, snapshot?.profileID == nil, snapshot?.loginRevision == nil { snapshot?.loginRevision = "" }
        cached = snapshot
        verifiedCLIIdentity = if let profileID, snapshot?.profileID == profileID, let identity = snapshot?.cliIdentity {
            identity
        } else if let profileID, savedQuota?.profileID == profileID {
            savedQuota?.cliIdentity
        } else { nil }
        automaticPollAnchor = snapshot?.fetchedAt
        let stale = Self.needsUpdate(snapshot, at: now())
        initialState = AntigravityQuotaState(status: snapshot == nil ? .idle : stale ? .stale : .success,
                                             snapshot: snapshot, isStale: stale, lastError: nil, retryAt: nil)
    }

    private static func diskSnapshotForContext(
        _ snapshot: AntigravityQuotaSnapshot, accountID: String?, profileID: String?,
        loginRevision: (@Sendable () -> String?)?, verifiedLoginRevision: String?, verifiedCLIIdentity: String?
    ) -> AntigravityQuotaSnapshot? {
        guard snapshot.accountID == accountID,
              profileID == nil || snapshot.profileID == nil || snapshot.profileID == profileID else { return nil }
        guard snapshot.profileID == nil, let loginRevision else { return snapshot }
        var copy = snapshot
        copy.loginRevision = snapshot.loginRevision ?? ""
        if let profileID, let verifiedLoginRevision, !verifiedLoginRevision.isEmpty,
           snapshot.loginRevision == verifiedLoginRevision, loginRevision() == verifiedLoginRevision,
           verifiedCLIIdentity == nil || snapshot.cliIdentity == nil || verifiedCLIIdentity == snapshot.cliIdentity {
            copy.profileID = profileID
        }
        return copy
    }

    private func currentObservedLoginRevision(raw: String?? = nil) -> ObservedLoginRevision {
        guard let loginRevision else { return .unavailable }
        let resolved = raw ?? loginRevision()
        if let resolved { return .value(resolved) }
        return .missing
    }

    private func currentCLIBinaryFingerprint() -> AntigravityQuotaCLI.BinaryFingerprint? {
        let resolvedURL = cli.executableURL ?? AntigravityQuotaCLI.findExecutable()
        return AntigravityQuotaCLI.binaryFingerprint(for: resolvedURL)
    }

    private func canRecoverFromAuthPause(observed: ObservedLoginRevision? = nil) -> Bool {
        guard let failedAt = authFailureRevision else { return true }
        let current = observed ?? currentObservedLoginRevision()
        switch current {
        case .unavailable, .missing:
            return false
        case .value:
            return current != failedAt
        }
    }

    private func canRecoverFromCLIPause() -> Bool {
        guard cliUnavailablePaused else { return true }
        guard customReader == nil else { return false }
        let current = currentCLIBinaryFingerprint()
        switch lastError {
        case .executableUnavailable:
            return current != nil
        case .unsupportedVersion:
            guard let current else { return false }
            return current != cliFailureFingerprint
        default:
            return true
        }
    }

    func currentTime() -> Date {
        now()
    }

    private func automaticDueDate(interval: TimeInterval) -> Date? {
        let scheduled = automaticPollAnchor?.addingTimeInterval(interval)
        guard let autoRetryAt else { return scheduled }
        return max(scheduled ?? autoRetryAt, autoRetryAt)
    }

    /// Returns the next due date, including any backoff, or nil for a persistent provider lock.
    func nextAutomaticPollDate(interval: TimeInterval? = nil) -> Date? {
        let interval = interval ?? autoRefreshInterval
        let current = state()
        switch current.lastError {
        case .providerRestricted, .protectionUnavailable:
            return nil
        case .rateLimited:
            return current.retryAt ?? now().addingTimeInterval(interval)
        case .authenticationRequired, .accessDenied:
            return canRecoverFromAuthPause() ? now() : now().addingTimeInterval(interval)
        case .executableUnavailable, .unsupportedVersion:
            return canRecoverFromCLIPause() ? now() : now().addingTimeInterval(interval)
        default:
            break
        }
        return automaticDueDate(interval: interval) ?? (current.status == .success ? now().addingTimeInterval(interval) : now())
    }

    private func readViaCLI() async throws -> AntigravityQuotaRead {
        let resolvedURL = cli.executableURL ?? AntigravityQuotaCLI.findExecutable()
        let currentNow = now()
        let fingerprint = AntigravityQuotaCLI.binaryFingerprint(for: resolvedURL)
        let skipVersionCheck: Bool
        if let fingerprint, let verified = verifiedCLI,
           verified.fingerprint == fingerprint, currentNow < verified.until {
            skipVersionCheck = true
        } else {
            skipVersionCheck = false
        }
        let reading = try await cli.readQuota(skipVersionCheck: skipVersionCheck, trackCLIIdentity: trackCLIIdentity)
        if !skipVersionCheck, let fingerprint {
            verifiedCLI = (fingerprint: fingerprint, until: now().addingTimeInterval(300))
        }
        return reading
    }

    private static func needsUpdate(_ snapshot: AntigravityQuotaSnapshot?, at now: Date) -> Bool {
        guard let snapshot else { return false }
        let age = now.timeIntervalSince(snapshot.fetchedAt)
        return age < 0 || age >= 20 || snapshot.groups.contains { group in
            group.buckets.contains { bucket in
                guard let resetTime = bucket.resetTime else { return false }
                return snapshot.fetchedAt < resetTime && resetTime <= now
            }
        }
    }

    func state() -> AntigravityQuotaState {
        if let requestGuard {
            let protectionError: AntigravityQuotaError?
            var deadline: Date?
            do {
                let requestGuard = try requestGuard.resolved()
                if try requestGuard.isRestricted() {
                    protectionError = .providerRestricted
                } else if let until = try requestGuard.rateLimitUntil(), until > now() {
                    protectionError = .rateLimited
                    deadline = until
                } else {
                    protectionError = nil
                }
            }
            catch { protectionError = .protectionUnavailable }
            if let protectionError {
                return AntigravityQuotaState(status: cached == nil ? .failed : .stale, snapshot: cached,
                                             isStale: cached != nil, lastError: protectionError, retryAt: deadline)
            }
        }
        if lastError == .rateLimited && (rateLimitDeadline.map { $0 <= now() } ?? true) {
            lastError = nil
            rateLimitDeadline = nil
        }
        if refreshTask == nil,
           let persisted = disk?.load(),
           var onDisk = Self.diskSnapshotForContext(persisted, accountID: accountID, profileID: profileID,
                                                   loginRevision: loginRevision, verifiedLoginRevision: verifiedLoginRevision,
                                                   verifiedCLIIdentity: verifiedCLIIdentity),
           onDisk.fetchedAt > (cached?.fetchedAt ?? .distantPast) {
            onDisk.retainAccountEmail(from: cached)
            cached = onDisk
            clearFailureState()
            automaticPollAnchor = onDisk.fetchedAt
        }
        let isStale = cached != nil && (lastError != nil || Self.needsUpdate(cached, at: now()))

        let status: AntigravityQuotaState.Status
        if refreshTask != nil {
            status = .loading
        } else {
            switch lastError {
            case .authenticationRequired: status = .authenticationRequired
            case .executableUnavailable, .unsupportedVersion: status = .cliUnavailable
            case nil: status = isStale ? .stale : cached == nil ? .idle : .success
            default: status = isStale ? .stale : .failed
            }
        }
        let displayedRetryAt = lastError == .rateLimited ? rateLimitDeadline : autoRetryAt
        return AntigravityQuotaState(status: status, snapshot: cached, isStale: isStale,
                                     lastError: lastError, retryAt: displayedRetryAt)
    }

    func shouldRefresh(force: Bool, interval: TimeInterval? = nil) -> Bool {
        shouldRefresh(force: force, observedLogin: nil, interval: interval ?? autoRefreshInterval)
    }

    private func shouldRefresh(force: Bool, observedLogin: ObservedLoginRevision?, interval: TimeInterval) -> Bool {
        let current = state()
        guard current.lastError != .providerRestricted,
              current.lastError != .protectionUnavailable,
              current.lastError != .rateLimited else {
            return false
        }
        if force {
            return lastManualAttempt.map { now().timeIntervalSince($0) >= 30 } ?? true
        }
        switch current.lastError {
        case .authenticationRequired, .accessDenied:
            return canRecoverFromAuthPause(observed: observedLogin)
        case .executableUnavailable, .unsupportedVersion:
            return canRecoverFromCLIPause()
        default:
            break
        }
        if let due = automaticDueDate(interval: interval) {
            return now() >= due
        }
        return current.status != .success
    }

    func establishSwitchedProfileQuota(
        verifyLogin: @escaping @Sendable (String) -> Bool
    ) async -> AntigravityQuotaState {
        guard trackCLIIdentity, verifiedCLIIdentity == nil else { return state() }
        return await refresh(force: true, verifySwitchedLogin: verifyLogin)
    }

    private func readQuota(
        recovery: Bool, reader: (@Sendable () async throws -> AntigravityQuotaRead)?
    ) async throws -> AntigravityQuotaRead {
        let source = reader ?? customReader
        if let requestGuard {
            return try await requestGuard.perform(recovery: recovery) {
                if let source { return try await source() }
                return try await self.readViaCLI()
            }
        }
        if let source { return try await source() }
        return try await readViaCLI()
    }

    func refresh(force: Bool = false, recovery: Bool = false, interval: TimeInterval? = nil,
                 verifySwitchedLogin: (@Sendable (String) -> Bool)? = nil,
                 reader: (@Sendable () async throws -> AntigravityQuotaRead)? = nil) async -> AntigravityQuotaState {
        let task: Task<AntigravityQuotaState, Never>
        let joinedTaskID: UUID
        if let existing = refreshTask, let existingID = refreshTaskID, !existing.isCancelled {
            task = existing
            joinedTaskID = existingID
        } else {
            guard !Task.isCancelled else { return state() }
            let before = loginRevision?()
            if let before, before != verifiedLoginRevision, verifySwitchedLogin?(before) == true {
                verifiedLoginRevision = before
            }
            let beforeObserved = currentObservedLoginRevision(raw: .some(before))
            let unlinked = loginRevision != nil && (before == nil || before != verifiedLoginRevision)
            if unlinked != isUnlinked {
                isUnlinked = unlinked
                if lastError != .authenticationRequired && lastError != .accessDenied {
                    lastError = nil
                    rateLimitDeadline = nil
                    autoRetryAt = nil
                    consecutiveTransientFailures = 0
                }
            }
            guard !Task.isCancelled,
                  recovery || shouldRefresh(force: force, observedLogin: beforeObserved, interval: interval ?? autoRefreshInterval) else {
                return state()
            }
            if force && !recovery { lastManualAttempt = now() }
            let generation = contextGeneration
            let taskID = UUID()
            let expectedAccountID = accountID
            let expectedProfileID = profileID
            let created = Task {
                var requestRevision = before
                do {
                    var reading = try await readQuota(recovery: recovery, reader: reader)
                    try Task.checkCancellation()
                    guard self.contextGeneration == generation, self.refreshTaskID == taskID else { return self.state() }
                    var after = loginRevision?()
                    // A first read can renew the login before a stable CLI identity has been established.
                    // Confirm the renewed credential and take a new reading against that verified revision.
                    if let renewed = after, renewed != requestRevision, verifySwitchedLogin?(renewed) == true {
                        verifiedLoginRevision = renewed
                        isUnlinked = false
                        requestRevision = renewed
                        try Task.checkCancellation()
                        reading = try await readQuota(recovery: recovery, reader: reader)
                        try Task.checkCancellation()
                        guard self.contextGeneration == generation, self.refreshTaskID == taskID else { return self.state() }
                        after = loginRevision?()
                    }
                    let revision = requestRevision == after ? requestRevision : nil
                    // Keychain revisions change on token renewal. The authenticated CLI identity is stable across it.
                    let revisionMatches = revision != nil && revision == verifiedLoginRevision
                    let identityMatches = verifiedCLIIdentity != nil && reading.cliIdentity == verifiedCLIIdentity
                    let identityConflicts = if let expected = verifiedCLIIdentity, let observed = reading.cliIdentity {
                        expected != observed
                    } else { false }
                    let verifiedProfileID = !identityConflicts && (loginRevision == nil || revisionMatches || identityMatches)
                        ? expectedProfileID : nil
                    if verifiedProfileID != nil {
                        verifiedCLIIdentity = reading.cliIdentity ?? verifiedCLIIdentity
                        if let revision { verifiedLoginRevision = revision }
                    }
                    let fetchedAt = now()
                    var snapshot = AntigravityQuotaSnapshot(accountID: expectedAccountID, groups: reading.groups,
                                                           fetchedAt: fetchedAt, subscriptionTier: reading.subscriptionTier,
                                                           profileID: verifiedProfileID,
                                                           loginRevision: loginRevision == nil ? nil : revision ?? "",
                                                           cliIdentity: verifiedProfileID == nil ? reading.cliIdentity : verifiedCLIIdentity,
                                                           accountEmail: reading.accountEmail)
                    snapshot.retainAccountEmail(from: cached)
                    cached = snapshot
                    do {
                        try disk?.save(snapshot)
                        if let profileCacheDirectory, let verifiedProfileID, snapshot.hasQuotaReading {
                            let url = profileCacheDirectory.appendingPathComponent(antigravityHexFilename(for: verifiedProfileID))
                            let profileCache = AntigravityQuotaCache(url: url)
                            if snapshot.fetchedAt >= (profileCache.load()?.fetchedAt ?? .distantPast) {
                                try profileCache.save(snapshot)
                            }
                        }
                    }
                    catch { NSLog("LimitArc could not save the Antigravity quota cache") }
                    clearFailureState()
                    automaticPollAnchor = fetchedAt
                } catch is CancellationError {
                    guard self.contextGeneration == generation, self.refreshTaskID == taskID else { return self.state() }
                    scheduleCancellationRetry()
                } catch {
                    guard self.contextGeneration == generation, self.refreshTaskID == taskID else { return self.state() }
                    if Task.isCancelled {
                        scheduleCancellationRetry()
                    } else {
                        let classified = error as? AntigravityQuotaError ?? .processIO
                        switch classified {
                        case .rateLimited:
                            clearFailureState(keepTransientCount: true)
                            rateLimitDeadline = requestGuard == nil ? now().addingTimeInterval(AntigravityRequestGuard.rateLimitCooldown) : nil
                        case .providerRestricted, .protectionUnavailable:
                            clearFailureState(keepTransientCount: true)
                        case .authenticationRequired, .accessDenied:
                            clearFailureState()
                            authFailureRevision = currentObservedLoginRevision(raw: .some(requestRevision))
                        case .executableUnavailable:
                            clearFailureState()
                            cliUnavailablePaused = true
                        case .unsupportedVersion:
                            clearFailureState()
                            cliFailureFingerprint = currentCLIBinaryFingerprint()
                            cliUnavailablePaused = true
                        default:
                            let previousRetryAt = autoRetryAt
                            clearFailureState(keepTransientCount: true)
                            let failedAt = now()
                            automaticPollAnchor = failedAt
                            if force {
                                autoRetryAt = max(previousRetryAt ?? .distantPast, failedAt.addingTimeInterval(Self.autoBackoffIntervals[0]))
                            } else {
                                consecutiveTransientFailures += 1
                                let index = min(consecutiveTransientFailures - 1, Self.autoBackoffIntervals.count - 1)
                                autoRetryAt = failedAt.addingTimeInterval(Self.autoBackoffIntervals[index])
                            }
                        }
                        lastError = classified
                    }
                }
                if self.contextGeneration == generation && self.refreshTaskID == taskID {
                    refreshTask = nil
                    refreshTaskID = nil
                }
                return state()
            }
            refreshTask = created
            refreshTaskID = taskID
            refreshWaiters.removeAll()
            task = created
            joinedTaskID = taskID
        }
        let waiterID = UUID()
        refreshWaiters.insert(waiterID)
        defer {
            if refreshTaskID == joinedTaskID {
                refreshWaiters.remove(waiterID)
            }
        }
        // Shared waiters only cancel the underlying task when no active waiter remains.
        return await withTaskCancellationHandler(
            operation: { await task.value },
            onCancel: {
                Task { await self.cancelWaiter(waiterID, taskID: joinedTaskID) }
            }
        )
    }

    private func clearFailureState(keepTransientCount: Bool = false) {
        lastError = nil
        rateLimitDeadline = nil
        autoRetryAt = nil
        if !keepTransientCount { consecutiveTransientFailures = 0 }
        authFailureRevision = nil
        cliFailureFingerprint = nil
        cliUnavailablePaused = false
    }

    private func scheduleCancellationRetry() {
        autoRetryAt = max(autoRetryAt ?? .distantPast, now().addingTimeInterval(5))
    }

    private func cancelWaiter(_ id: UUID, taskID: UUID) {
        guard refreshTaskID == taskID else { return }
        refreshWaiters.remove(id)
        if refreshWaiters.isEmpty {
            refreshTask?.cancel()
            refreshTask = nil
            refreshTaskID = nil
            scheduleCancellationRetry()
        }
    }

    func cancelRefresh() {
        let hadTask = refreshTask != nil
        refreshWaiters.removeAll()
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        if hadTask { scheduleCancellationRetry() }
    }

    func cancelRefreshAndWait() async {
        let task = refreshTask
        cancelRefresh()
        _ = await task?.value
    }

    func recoveryBlockedByUnverifiedLogin() -> Bool {
        guard let requestGuard else { return false }
        return (try? requestGuard.resolved().allowsRecovery) == false
    }

    /// Replaces the active local CLI session context after switching accounts,
    /// without issuing any automatic network request.
    func replaceActiveContext(
        accountID: String?,
        profileID: String? = nil,
        cachedSnapshot: AntigravityQuotaSnapshot?,
        requestGuard: AntigravityRequestGuard?,
        verifiedLoginRevision: String? = nil
    ) -> AntigravityQuotaState {
        contextGeneration &+= 1
        cancelRefresh()
        refreshTask = nil
        refreshTaskID = nil
        self.accountID = accountID
        self.profileID = profileID
        self.verifiedLoginRevision = verifiedLoginRevision
        self.verifiedCLIIdentity = cachedSnapshot?.cliIdentity
        self.requestGuard = requestGuard
        self.isUnlinked = false
        clearFailureState()
        self.lastManualAttempt = nil
        self.automaticPollAnchor = now()
        if var snap = cachedSnapshot {
            snap.accountID = accountID
            if let profileID {
                snap.profileID = profileID
            }
            self.cached = snap
            if let disk {
                try? disk.save(snap)
            }
        } else {
            self.cached = nil
            if let disk {
                try? FileManager.default.removeItem(at: disk.url)
            }
        }
        return state()
    }
}

enum AntigravityUsageJSON {
    private struct Response: Decodable {
        struct Command: Decodable {
            let name: String
            let data: Payload?
        }

        struct Payload: Decodable {
            let groups: [Group]
            let tierDisplayName: String?

            enum CodingKeys: String, CodingKey { case groups, tierDisplayName }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                groups = try fields.decode([Group].self, forKey: .groups)
                tierDisplayName = try? fields.decode(String.self, forKey: .tierDisplayName)
            }
        }

        struct Group: Decodable {
            let name: String?
            let description: String?
            let buckets: [Bucket]
        }

        struct Bucket: Decodable {
            let id: String?
            let name: String?
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?
        }

        let status: String
        let command: Command?
    }

    static func parse(_ data: Data) throws -> [AntigravityQuotaGroup] {
        try reading(data).groups
    }

    static func reading(_ data: Data) throws -> AntigravityQuotaRead {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data),
              response.status == "SUCCESS", let command = response.command,
              command.name == "usage", let payload = command.data else {
            throw AntigravityQuotaError.invalidResponse
        }

        return AntigravityQuotaRead(groups: try normalize(payload),
                                    subscriptionTier: AntigravityQuotaCLI.safeTier(payload.tierDisplayName))
    }

    private static func normalize(_ payload: Response.Payload) throws -> [AntigravityQuotaGroup] {
        var groupOccurrences: [String: Int] = [:]
        return try payload.groups.map { group in
            guard let name = group.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AntigravityQuotaError.invalidResponse
            }
            let groupID = AntigravityQuotaGroup.ID(name: name, occurrence: groupOccurrences[name, default: 0])
            groupOccurrences[name, default: 0] += 1
            var bucketOccurrences: [String: Int] = [:]
            let buckets = try group.buckets.map { bucket in
                guard let key = bucket.id, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AntigravityQuotaError.invalidResponse
                }
                let id = AntigravityQuotaBucket.ID(group: groupID, bucketID: key,
                                                    occurrence: bucketOccurrences[key, default: 0])
                bucketOccurrences[key, default: 0] += 1
                let fraction = bucket.remainingFraction.flatMap { (0...1).contains($0) ? $0 : nil }
                let resetTime = bucket.resetTime.flatMap(parseAntigravityISO8601).flatMap {
                    $0.timeIntervalSince1970 > 1 ? $0 : nil
                }
                return AntigravityQuotaBucket(id: id, name: bucket.name, window: bucket.window,
                                               remainingFraction: fraction, resetTime: resetTime)
            }
            return AntigravityQuotaGroup(id: groupID, name: name, description: group.description, buckets: buckets)
        }
    }
}

struct AntigravityQuotaCLI: Sendable {
    struct BinaryFingerprint: Equatable, Sendable {
        let path: String
        let resolvedPath: String
        let modified: Date?
        let fileSize: Int?
        let inode: UInt64?
    }

    static let minimumVersion = [1, 5, 22]
    static let minimumVersionLabel = "1.5.22"

    let executableURL: URL?
    let timeout: Duration

    private static let maxOutputSize = 1_048_576
    private static let usageArguments = ["usage", "--output-format", "json"]

    static func binaryFingerprint(for url: URL?) -> BinaryFingerprint? {
        guard let url else { return nil }
        let resolved = url.resolvingSymlinksInPath()
        let manager = FileManager.default
        guard manager.isExecutableFile(atPath: resolved.path),
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        var info = stat()
        let inode: UInt64? = stat(resolved.path, &info) == 0 ? info.st_ino : nil
        return BinaryFingerprint(
            path: url.path,
            resolvedPath: resolved.path,
            modified: values.contentModificationDate,
            fileSize: values.fileSize,
            inode: inode
        )
    }

    func read(skipVersionCheck: Bool = false) async throws -> [AntigravityQuotaGroup] {
        try await readQuota(skipVersionCheck: skipVersionCheck, trackCLIIdentity: false).groups
    }

    func readQuota(skipVersionCheck: Bool, trackCLIIdentity: Bool) async throws -> AntigravityQuotaRead {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        guard let executable = executableURL ?? Self.findExecutable() else {
            throw AntigravityQuotaError.executableUnavailable
        }

        if !skipVersionCheck {
            _ = try await Self.version(of: executable, deadline: deadline)
        }

        let logDirectory = trackCLIIdentity ? Self.makePrivateLogDirectory() : nil
        defer {
            if let logDirectory { try? FileManager.default.removeItem(at: logDirectory) }
        }
        let log = logDirectory?.appendingPathComponent("agy.log")
        let loggingArguments = log.map { ["--log-file", $0.path] } ?? []
        let usage = try await Self.run(executable, arguments: loggingArguments + Self.usageArguments, deadline: deadline)
        guard usage.exitCode == 0 else {
            throw Self.classifyFailure(stdout: usage.stdout, stderr: usage.stderr, timedOut: false)
        }
        do {
            var reading = try AntigravityUsageJSON.reading(usage.stdout)
            if let log, let file = try? FileHandle(forReadingFrom: log),
               let data = try? Self.readCapture(file), let email = Self.accountEmail(in: data) {
                reading.cliIdentity = Self.identityHash(forEmail: email)
                reading.accountEmail = email
                if reading.subscriptionTier == nil {
                    reading.subscriptionTier = Self.reportedTier(in: data)
                }
            }
            return reading
        } catch {
            // Diagnostics stay inside the provider. Expose only a classified error.
            let classified = Self.classifyFailure(stdout: usage.stdout, stderr: usage.stderr, timedOut: false)
            if classified == .providerRestricted || classified == .rateLimited || classified == .authenticationRequired {
                throw classified
            }
            throw error
        }
    }

    private static func makePrivateLogDirectory() -> URL? {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("LimitArc-agy-identity.XXXXXX")
        var path = Array(template.path.utf8CString)
        guard mkdtemp(&path) != nil else { return nil }
        return URL(fileURLWithPath: String(decoding: path.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self),
                   isDirectory: true)
    }

    static func accountEmail(in log: Data) -> String? {
        let text = String(decoding: log, as: UTF8.self)
        let source = text as NSString
        let pattern = #"(?m)\bserver_oauth\.go:\d+\]\s+applyAuthResult: email=([^\s,@]+@[^\s,@]+), authMethod=consumer(?:,|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let inText = NSRange(location: 0, length: source.length)
        let identities = Set(regex.matches(in: text, range: inText).map {
            source.substring(with: $0.range(at: 1)).lowercased()
        })
        return identities.count == 1 ? identities.first : nil
    }

    static func safeTier(_ raw: String?) -> String? {
        guard let tier = raw?.trimmingCharacters(in: .whitespacesAndNewlines), (1...64).contains(tier.count),
              tier.range(of: #"^[\p{L}\p{N}][\p{L}\p{N} ._+()/-]*$"#, options: .regularExpression) != nil else {
            return nil
        }
        return tier
    }

    static func reportedTier(in log: Data) -> String? {
        // Use only the provider's tier update for this usage invocation.
        let source = String(decoding: log, as: UTF8.self) as NSString
        let pattern = #"(?m)\b[\w-]+\.go:\d+\]\s+\[AuthProvider\] SetUserTier called with userTier: "([^"\r\n]*)", tierDisplayName: "([^"\r\n]*)"\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let last = regex.matches(in: source as String, range: NSRange(location: 0, length: source.length)).last else {
            return nil
        }
        if let display = safeTier(source.substring(with: last.range(at: 2))) { return display }
        switch source.substring(with: last.range(at: 1)).lowercased() {
        case "free-tier": return "Free"
        case "g1-pro-tier": return "Pro"
        case "g1-ultra-tier": return "Ultra"
        default: return safeTier(source.substring(with: last.range(at: 1)))
        }
    }

    static func identityHash(forEmail email: String) -> String {
        let digest = SHA256.hash(data: Data("agy-consumer-account:\(email.lowercased())".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func containsTransientNetworkOrTimeoutError(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        let pattern = #"(?:HTTP(?:/\d+(?:\.\d+)?)?\s*:?\s*50[234]\b|\b50[234]\s+(?:Bad Gateway|Service Unavailable|Gateway Time-?out)\b|\b(?:status(?:_code|Code)?|code)"?\s*[:=]\s*"?50[234]\b|\b(?:Service Unavailable|Bad Gateway|Gateway Time-?out)\b|\b(?:unexpected\s+)?EOF\b|\b(?:proxyconnect|dial\s+tcp|connection\s+refused|connection\s+reset|network\s+is\s+unreachable|no\s+such\s+host|broken\s+pipe|no\s+route\s+to\s+host|host\s+is\s+down|temporary\s+failure\s+in\s+name\s+resolution)\b|\b(?:context\s+)?deadline\s+exceeded\b|\b(?:timed\s+out|i/o\s+timeout|tls\s+handshake\s+timeout|client\.timeout|connect\s+timeout|read\s+timeout|request\s+timeout)\b)"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func containsAuthenticationPrompt(_ data: Data) -> Bool {
        guard !containsTransientNetworkOrTimeoutError(data) else { return false }
        let pattern = #"\b(?:unauthenticated|authentication required|not (?:signed|logged) in(?:to)?|please (?:sign|log) in|401 unauthorized|invalid_grant|token (?:has been )?(?:expired or )?revoked)\b"#
        return String(decoding: data, as: UTF8.self)
            .range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func classifyFailure(stdout: Data, stderr: Data, timedOut: Bool = false) -> AntigravityQuotaError {
        if let diagnostic = AntigravityRequestGuard.diagnosticError(in: stderr)
            ?? AntigravityRequestGuard.diagnosticError(in: stdout) {
            return diagnostic
        }
        if containsTransientNetworkOrTimeoutError(stderr) || containsTransientNetworkOrTimeoutError(stdout) {
            return timedOut ? .timedOut : .commandFailed
        }
        if containsAuthenticationPrompt(stderr) || containsAuthenticationPrompt(stdout) {
            return .authenticationRequired
        }
        return timedOut ? .timedOut : .commandFailed
    }

    static func version(of executable: URL, deadline: ContinuousClock.Instant) async throws -> String {
        let version = try await Self.run(executable, arguments: ["--version"], deadline: deadline)
        let parts = String(decoding: version.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        let numericVersion = parts.compactMap { Int($0) }
        guard version.exitCode == 0, parts.count == 3, numericVersion.count == 3,
              numericVersion.allSatisfy({ $0 >= 0 }),
              !numericVersion.lexicographicallyPrecedes(Self.minimumVersion) else {
            throw AntigravityQuotaError.unsupportedVersion
        }

        return parts.joined(separator: ".")
    }

    static func findExecutable() -> URL? {
        let manager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") } + [
            manager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin", "/usr/local/bin",
        ]
        return directories.lazy.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("agy") }
            .first { url in
                let resolved = url.resolvingSymlinksInPath()
                return manager.isExecutableFile(atPath: resolved.path) &&
                    (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
    }

    struct Output {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    static func defaultEnvironment(inheriting environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = environment
        // The menu can outlive a launcher that provided a temporary CA bundle.
        for key in ["SSL_CERT_FILE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "GIT_SSL_CAINFO"] {
            guard let path = env[key], path.hasPrefix("/") else { continue }
            var info = stat()
            if stat(path, &info) == -1 && errno == ENOENT {
                env.removeValue(forKey: key)
            }
        }
        let manager = FileManager.default
        let extra = [
            manager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var combined = existing
        for dir in extra where !combined.contains(dir) {
            combined.append(dir)
        }
        env["PATH"] = combined.joined(separator: ":")
        return env
    }

    static func run(_ executable: URL, arguments: [String],
                    deadline: ContinuousClock.Instant, environment: [String: String]? = nil,
                    cwd: URL? = nil) async throws -> Output {
        let clock = ContinuousClock()
        try Task.checkCancellation()
        guard clock.now < deadline else { throw AntigravityQuotaError.timedOut }
        let stdout = try captureFile()
        let stderr = try captureFile()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment ?? defaultEnvironment()
        process.currentDirectoryURL = cwd ?? FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() } catch { throw AntigravityQuotaError.executableUnavailable }

        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard clock.now < deadline else { throw AntigravityQuotaError.timedOut }
                try checkSize(stdout)
                try checkSize(stderr)
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            guard clock.now < deadline else { throw AntigravityQuotaError.timedOut }
            let output = try Output(exitCode: process.terminationStatus, stdout: readCapture(stdout), stderr: readCapture(stderr))
            if let diagnostic = AntigravityRequestGuard.diagnosticError(in: output.stderr)
                ?? (output.exitCode != 0 ? AntigravityRequestGuard.diagnosticError(in: output.stdout) : nil) {
                throw diagnostic
            }
            return output
        } catch {
            if process.isRunning {
                process.terminate()
                // Give the CLI time to stop even when the Swift task has been cancelled.
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(150)) {
                        continuation.resume()
                    }
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            let capturedStdout = (try? readCapture(stdout)) ?? Data()
            let capturedStderr = (try? readCapture(stderr)) ?? Data()
            if let diagnostic = AntigravityRequestGuard.diagnosticError(in: capturedStderr)
                ?? AntigravityRequestGuard.diagnosticError(in: capturedStdout) {
                throw diagnostic
            }
            if error as? AntigravityQuotaError == .timedOut {
                throw Self.classifyFailure(stdout: capturedStdout, stderr: capturedStderr, timedOut: true)
            }
            throw error
        }
    }

    // Anonymous captures keep the two streams separate without pipe backpressure
    // or a readable diagnostic file left behind by the app.
    private static func captureFile() throws -> FileHandle {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("limitArc-agy.XXXXXX")
        var path = Array(template.path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw AntigravityQuotaError.processIO }
        guard unlink(&path) == 0 else {
            close(descriptor)
            throw AntigravityQuotaError.processIO
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func checkSize(_ file: FileHandle) throws {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw AntigravityQuotaError.processIO }
        guard info.st_size <= maxOutputSize else { throw AntigravityQuotaError.outputLimitExceeded }
    }

    private static func readCapture(_ file: FileHandle) throws -> Data {
        try checkSize(file)
        do {
            try file.seek(toOffset: 0)
            return try file.read(upToCount: maxOutputSize) ?? Data()
        } catch {
            throw AntigravityQuotaError.processIO
        }
    }
}
