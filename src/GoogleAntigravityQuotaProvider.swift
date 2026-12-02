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
        let matches = buckets.filter { $0.window?.lowercased() == window }
        return matches.first { ["gemini-" + window, "3p-" + window].contains($0.id.bucketID) } ?? matches.first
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

    var remainingPercent: Double? { remainingFraction.map { $0 * 100 } }

    func estimatedReset(fetchedAt: Date, now: Date) -> Bool {
        guard window?.lowercased() == "5h", let resetTime else { return false }
        return fetchedAt < resetTime && resetTime <= now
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

    private var marker: URL {
        directory.appendingPathComponent(antigravityHexFilename(for: accountID))
            .deletingPathExtension().appendingPathExtension("lock")
    }

    private var rateLimitFile: URL { marker.deletingPathExtension().appendingPathExtension("retry-at") }

    func rateLimitUntil() throws -> Date? {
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
        if !recovery, try isRestricted() { throw AntigravityQuotaError.providerRestricted }
        try checkRateLimit()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw AntigravityQuotaError.protectionUnavailable }
        let fd = open(marker.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AntigravityQuotaError.protectionUnavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? AntigravityQuotaError.requestInProgress : .protectionUnavailable
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw AntigravityQuotaError.protectionUnavailable }
        let restricted = try Self.isRestricted(info)
        if restricted && !recovery { throw AntigravityQuotaError.providerRestricted }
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
}

private struct AntigravityQuotaCache {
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
    private let cli: AntigravityQuotaCLI
    private let customReader: (@Sendable () async throws -> AntigravityQuotaRead)?
    private var accountID: String?
    private var profileID: String?
    private let now: @Sendable () -> Date
    private let disk: AntigravityQuotaCache?
    private var requestGuard: AntigravityRequestGuard?
    nonisolated let initialState: AntigravityQuotaState
    private var cached: AntigravityQuotaSnapshot?
    private var lastError: AntigravityQuotaError?
    private var retryAt: Date?
    private var lastManualAttempt: Date?
    private var verifiedCLI: (path: String, modified: Date?, until: Date)?
    private var refreshTask: Task<AntigravityQuotaState, Never>?
    private var refreshWaiters: Set<UUID> = []
    private var contextGeneration: UInt64 = 0

    init(executableURL: URL? = nil, cacheURL: URL? = nil, timeout: Duration = .seconds(25),
         accountID: String? = nil, profileID: String? = nil,
         reader: (@Sendable () async throws -> AntigravityQuotaRead)? = nil,
         requestGuard: AntigravityRequestGuard? = nil,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.accountID = accountID
        self.profileID = profileID
        self.requestGuard = requestGuard
        self.cli = AntigravityQuotaCLI(executableURL: executableURL, timeout: timeout)
        self.customReader = reader
        self.now = now
        disk = cacheURL.map(AntigravityQuotaCache.init)
        let snapshot = disk?.load().flatMap {
            Self.diskSnapshotMatchesContext($0, accountID: accountID, profileID: profileID) ? $0 : nil
        }
        cached = snapshot
        let stale = Self.needsUpdate(snapshot, at: now())
        initialState = AntigravityQuotaState(status: snapshot == nil ? .idle : stale ? .stale : .success,
                                             snapshot: snapshot, isStale: stale, lastError: nil, retryAt: nil)
    }

    private static func diskSnapshotMatchesContext(_ snapshot: AntigravityQuotaSnapshot,
                                                 accountID: String?,
                                                 profileID: String?) -> Bool {
        snapshot.accountID == accountID && (profileID == nil || snapshot.profileID == nil || snapshot.profileID == profileID)
    }

    private func readViaCLI() async throws -> AntigravityQuotaRead {
        let resolvedURL = cli.executableURL ?? AntigravityQuotaCLI.findExecutable()
        let currentNow = now()
        let modified = resolvedURL.flatMap {
            try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        let skipVersionCheck: Bool
        if let resolvedURL, let verified = verifiedCLI,
           verified.path == resolvedURL.path, verified.modified == modified, currentNow < verified.until {
            skipVersionCheck = true
        } else {
            skipVersionCheck = false
        }
        let groups = try await cli.read(skipVersionCheck: skipVersionCheck)
        if !skipVersionCheck, let resolvedURL {
            verifiedCLI = (path: resolvedURL.path, modified: modified, until: now().addingTimeInterval(300))
        }
        return AntigravityQuotaRead(groups: groups)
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
        if lastError == .rateLimited && (retryAt.map { $0 <= now() } ?? true) {
            lastError = nil
            retryAt = nil
        }
        if refreshTask == nil,
           let onDisk = disk?.load(),
           Self.diskSnapshotMatchesContext(onDisk, accountID: accountID, profileID: profileID),
           onDisk.fetchedAt > (cached?.fetchedAt ?? .distantPast) {
            cached = onDisk
            lastError = nil
            retryAt = nil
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
        return AntigravityQuotaState(status: status, snapshot: cached, isStale: isStale,
                                     lastError: lastError, retryAt: retryAt)
    }

    func shouldRefresh(force: Bool) -> Bool {
        let current = state()
        return current.lastError != .providerRestricted && current.lastError != .protectionUnavailable
            && current.lastError != .rateLimited
            && (current.retryAt.map { now() >= $0 } ?? true)
            && (force ? lastManualAttempt.map { now().timeIntervalSince($0) >= 30 } ?? true : current.status != .success)
    }

    func refresh(force: Bool = false, recovery: Bool = false,
                 reader: (@Sendable () async throws -> AntigravityQuotaRead)? = nil) async -> AntigravityQuotaState {
        let task: Task<AntigravityQuotaState, Never>
        if let existing = refreshTask {
            task = existing
        } else {
            guard !Task.isCancelled, recovery || shouldRefresh(force: force) else { return state() }
            if force && !recovery { lastManualAttempt = now() }
            let generation = contextGeneration
            let expectedAccountID = accountID
            let expectedProfileID = profileID
            let created = Task {
                do {
                    let reading: AntigravityQuotaRead
                    if let overrideReader = reader ?? customReader {
                        reading = try await overrideReader()
                    } else if let requestGuard {
                        reading = try await requestGuard.perform(recovery: recovery) {
                            try await self.readViaCLI()
                        }
                    } else {
                        reading = try await readViaCLI()
                    }
                    try Task.checkCancellation()
                    guard self.contextGeneration == generation else { return self.state() }
                    let snapshot = AntigravityQuotaSnapshot(accountID: expectedAccountID, groups: reading.groups,
                                                           fetchedAt: now(), subscriptionTier: reading.subscriptionTier,
                                                           profileID: expectedProfileID)
                    cached = snapshot
                    do { try disk?.save(snapshot) }
                    catch { NSLog("LimitArc could not save the Antigravity quota cache") }
                    lastError = nil
                    retryAt = nil
                } catch is CancellationError {
                    guard self.contextGeneration == generation else { return self.state() }
                    retryAt = max(retryAt ?? .distantPast, now().addingTimeInterval(5))
                } catch {
                    guard self.contextGeneration == generation else { return self.state() }
                    lastError = error as? AntigravityQuotaError ?? .processIO
                    if lastError == .rateLimited {
                        retryAt = requestGuard == nil ? now().addingTimeInterval(AntigravityRequestGuard.rateLimitCooldown) : nil
                    } else {
                        retryAt = now().addingTimeInterval(30)
                    }
                }
                if self.contextGeneration == generation {
                    refreshTask = nil
                }
                return state()
            }
            refreshTask = created
            task = created
        }
        let waiterID = UUID()
        refreshWaiters.insert(waiterID)
        defer { refreshWaiters.remove(waiterID) }
        // Shared waiters only cancel the underlying task when no active waiter remains.
        return await withTaskCancellationHandler(
            operation: { await task.value },
            onCancel: {
                Task { await self.cancelWaiter(waiterID) }
            }
        )
    }

    private func cancelWaiter(_ id: UUID) {
        refreshWaiters.remove(id)
        if refreshWaiters.isEmpty {
            refreshTask?.cancel()
        }
    }

    func cancelRefresh() {
        refreshWaiters.removeAll()
        refreshTask?.cancel()
    }

    /// Replaces the active local CLI session context after switching accounts,
    /// without issuing any automatic network request.
    func replaceActiveContext(
        accountID: String?,
        profileID: String? = nil,
        cachedSnapshot: AntigravityQuotaSnapshot?,
        requestGuard: AntigravityRequestGuard?
    ) -> AntigravityQuotaState {
        contextGeneration &+= 1
        cancelRefresh()
        refreshTask = nil
        self.accountID = accountID
        self.profileID = profileID
        self.requestGuard = requestGuard
        self.lastError = nil
        self.retryAt = nil
        self.lastManualAttempt = nil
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
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data),
              response.status == "SUCCESS", let command = response.command,
              command.name == "usage", let payload = command.data else {
            throw AntigravityQuotaError.invalidResponse
        }

        return try normalize(payload)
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
                let resetTime = bucket.resetTime.flatMap(parseAntigravityISO8601)
                return AntigravityQuotaBucket(id: id, name: bucket.name, window: bucket.window,
                                               remainingFraction: fraction, resetTime: resetTime)
            }
            return AntigravityQuotaGroup(id: groupID, name: name, description: group.description, buckets: buckets)
        }
    }
}

struct AntigravityQuotaCLI: Sendable {
    let executableURL: URL?
    let timeout: Duration

    private static let maxOutputSize = 1_048_576
    private static let usageArguments = ["-p", "/usage", "--output-format", "json",
                                         "--settings", #"{"disableSlashCommands":false}"#]

    func read(skipVersionCheck: Bool = false) async throws -> [AntigravityQuotaGroup] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        guard let executable = executableURL ?? Self.findExecutable() else {
            throw AntigravityQuotaError.executableUnavailable
        }

        if !skipVersionCheck {
            _ = try await Self.version(of: executable, deadline: deadline)
        }

        let usage = try await Self.run(executable, arguments: Self.usageArguments, deadline: deadline)
        do {
            guard usage.exitCode == 0 else { throw AntigravityQuotaError.commandFailed }
            return try AntigravityUsageJSON.parse(usage.stdout)
        } catch {
            // Diagnostics stay inside the provider. Expose only a classified error.
            if let diagnostic = AntigravityRequestGuard.diagnosticError(in: usage.stdout) {
                throw diagnostic
            }
            if Self.containsAuthenticationPrompt(usage.stderr) || Self.containsAuthenticationPrompt(usage.stdout) {
                throw AntigravityQuotaError.authenticationRequired
            }
            throw error
        }
    }

    static func containsAuthenticationPrompt(_ data: Data) -> Bool {
        let pattern = #"\b(?:unauthenticated|authentication required|not (?:signed|logged) in|please (?:sign|log) in|401 unauthorized)\b"#
        return String(decoding: data, as: UTF8.self)
            .range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func version(of executable: URL, deadline: ContinuousClock.Instant) async throws -> String {
        let version = try await Self.run(executable, arguments: ["--version"], deadline: deadline)
        let parts = String(decoding: version.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        let numericVersion = parts.compactMap { Int($0) }
        guard version.exitCode == 0, parts.count == 3, numericVersion.count == 3,
              numericVersion.allSatisfy({ $0 >= 0 }),
              !numericVersion.lexicographicallyPrecedes([1, 5, 9]) else {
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

    static func defaultEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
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
            if let stderr = try? readCapture(stderr), let diagnostic = AntigravityRequestGuard.diagnosticError(in: stderr) {
                throw diagnostic
            }
            if error as? AntigravityQuotaError == .timedOut,
               let diagnostic = try? readCapture(stderr),
               String(decoding: diagnostic, as: UTF8.self).localizedCaseInsensitiveContains("authentication required") {
                throw AntigravityQuotaError.authenticationRequired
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
