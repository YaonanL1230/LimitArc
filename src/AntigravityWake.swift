import Foundation

enum AntigravityWakePool: String, Sendable {
    case gemini
    case claudeGPT = "claude_gpt"

    func accepts(model: String) -> Bool {
        switch self {
        case .gemini: return model.hasPrefix("gemini-") && !model.contains("orchestrator")
        case .claudeGPT: return model.hasPrefix("claude-") || model.hasPrefix("gpt-")
        }
    }

    func sample(_ groups: [AntigravityQuotaGroup], at date: Date = Date()) -> AntigravityWakeSample? {
        let prefix = self == .gemini ? "gemini" : "3p"
        let buckets = groups.flatMap(\.buckets)
        let fiveHour = buckets.filter { $0.id.bucketID == prefix + "-5h" && $0.window?.lowercased() == "5h" }
        let weekly = buckets.filter { $0.id.bucketID == prefix + "-weekly" && $0.window?.lowercased() == "weekly" }
        guard fiveHour.count == 1, weekly.count == 1, fiveHour[0].id.group == weekly[0].id.group,
              let fiveHourRemaining = fiveHour[0].remainingFraction, let weeklyRemaining = weekly[0].remainingFraction else {
            return nil
        }
        return AntigravityWakeSample(sampledAt: date, fiveHourRemaining: fiveHourRemaining,
                                     weeklyRemaining: weeklyRemaining, resetAt: fiveHour[0].resetTime)
    }
}

struct AntigravityWakeSample: Encodable, Sendable {
    let sampledAt: Date
    let fiveHourRemaining: Double
    let weeklyRemaining: Double
    let resetAt: Date?

    func windowChange(from before: Self, confirmedBy earlier: Self, requestStartedAt: Date, requestFinishedAt: Date) -> String {
        guard let resetAt, let earlierReset = earlier.resetAt, resetAt > sampledAt,
              abs(resetAt.timeIntervalSince(earlierReset)) <= 1 else { return "unverified" }
        if let previous = before.resetAt, resetAt == previous, fiveHourRemaining == before.fiveHourRemaining {
            return "unchanged"
        }
        // A started window must show actual quota usage and a stable reset anchored to the window open.
        guard fiveHourRemaining < 1 else { return "unverified" }
        if let previous = before.resetAt, before.fiveHourRemaining == 1, previous > before.sampledAt {
            let drift = resetAt.timeIntervalSince(previous)
            let maxForward = max(0, requestFinishedAt.timeIntervalSince(before.sampledAt)) + 30
            guard drift >= -15, drift <= maxForward else { return "unverified" }
            return "advanced"
        }
        let horizon = resetAt.timeIntervalSince(requestStartedAt)
        guard horizon >= 3 * 3600 - 30, horizon <= 6 * 3600 + 30 else { return "unverified" }
        return before.resetAt == nil ? "appeared" : "advanced"
    }
}

struct AntigravityWakeResult: Encodable, Sendable {
    let status: String
    var reason: String? = nil
    var attempted = false
    var before: AntigravityWakeSample? = nil
    var firstAfter: AntigravityWakeSample? = nil
    var after: AntigravityWakeSample? = nil
    var requestStartedAt: Date? = nil
    var requestFinishedAt: Date? = nil
    var window = "unverified"
}

enum AntigravityWake {
    private struct LoginChanged: Error {}

    private static let settings =
        #"{"useG1Credits":false,"agentMode":"","toolPermission":"request-review","permissions":{"deny":["read_file(*)","write_file(*)","command(*)","mcp(*)","read_url(*)","execute_url(*)"]}}"#

    static func isTransientPreflightError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is URLError { return true }
        switch error {
        case AntigravityQuotaError.timedOut,
             AntigravityQuotaError.commandFailed,
             AntigravityQuotaError.processIO,
             AntigravityQuotaError.invalidResponse:
            return true
        default:
            return false
        }
    }

    static func withPreflightRetry<T>(
        attempts: Int = 3,
        initialDelay: Duration = .milliseconds(1500),
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        precondition(attempts >= 1)
        var delay = initialDelay
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                guard attempt < attempts, isTransientPreflightError(error) else {
                    throw error
                }
                attempt += 1
                try await Task.sleep(for: delay)
                delay += delay
            }
        }
    }

    static func reusablePreflightSample(
        from snapshot: AntigravityQuotaSnapshot?,
        accountID: String,
        loginRevision: String?,
        pool: AntigravityWakePool,
        maxAge: TimeInterval,
        now: Date = Date()
    ) -> AntigravityWakeSample? {
        guard let snapshot, snapshot.accountID == accountID,
              let loginRevision, !loginRevision.isEmpty, snapshot.loginRevision == loginRevision else { return nil }
        let age = now.timeIntervalSince(snapshot.fetchedAt)
        guard age >= 0, age <= maxAge else { return nil }
        return pool.sample(snapshot.groups, at: snapshot.fetchedAt)
    }

    static func check(id: String = AntigravityQuotaSnapshot.currentAccountID, pool: AntigravityWakePool,
                      model: String, preview: Bool, executableURL: URL? = nil, quotaCacheURL: URL? = nil,
                      requestGuard: AntigravityRequestGuard? = nil,
                      loginRevision: @Sendable () -> String? = { nil }) async -> AntigravityWakeResult {
        if let requestGuard {
            do {
                return try await requestGuard.perform(requestError: {
                    switch $0.reason {
                    case "provider_restricted": return .providerRestricted
                    case "rate_limited": return .rateLimited
                    default: return nil
                    }
                }) {
                    await check(id: id, pool: pool, model: model, preview: preview,
                                executableURL: executableURL, quotaCacheURL: quotaCacheURL, loginRevision: loginRevision)
                }
            } catch {
                return .init(status: "skipped", reason: reason(for: error))
            }
        }
        guard pool.accepts(model: model) else { return .init(status: "skipped", reason: "model_pool_mismatch") }
        guard let executable = executableURL ?? AntigravityQuotaCLI.findExecutable() else {
            return .init(status: "skipped", reason: "agy_unavailable")
        }
        let quota = AntigravityQuotaCLI(executableURL: executable, timeout: .seconds(25))
        // The shared lock serializes LimitArc, but an external client can change the
        // Keychain between separate CLI invocations. Keep one revision for the run.
        let revision = loginRevision()
        do {
            _ = try await withPreflightRetry(attempts: 2, initialDelay: .milliseconds(500)) {
                try await AntigravityQuotaCLI.version(of: executable, deadline: .now.advanced(by: .seconds(8)))
            }
            guard let revision, !revision.isEmpty else { throw AntigravityQuotaError.protectionUnavailable }
            @Sendable func checkLogin() throws {
                guard loginRevision() == revision else { throw LoginChanged() }
            }
            try checkLogin()

            func liveSample(attempts: Int, initialDelay: Duration) async throws -> AntigravityWakeSample? {
                try await withPreflightRetry(attempts: attempts, initialDelay: initialDelay) {
                    try checkLogin()
                    let groups = try await quota.read(skipVersionCheck: true)
                    try checkLogin()
                    let now = Date()
                    if let quotaCacheURL {
                        let cache = AntigravityQuotaCache(url: quotaCacheURL)
                        var snapshot = AntigravityQuotaSnapshot(accountID: id, groups: groups, fetchedAt: now,
                                                               loginRevision: revision)
                        snapshot.retainAccountEmail(from: cache.load())
                        try? cache.save(snapshot)
                    }
                    return pool.sample(groups, at: now)
                }
            }

            let cachedSnapshot = quotaCacheURL
                .flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: $0) }
            let before: AntigravityWakeSample
            if let reused = reusablePreflightSample(
                from: cachedSnapshot,
                accountID: id,
                loginRevision: revision,
                pool: pool,
                maxAge: preview ? 15 : 45
            ) {
                before = reused
            } else {
                let live: AntigravityWakeSample?
                do {
                    live = try await liveSample(attempts: 3, initialDelay: .milliseconds(1500))
                } catch AntigravityQuotaError.commandFailed {
                    return .init(status: "skipped", reason: "quota_unavailable")
                }
                guard let live else {
                    return .init(status: "skipped", reason: "quota_unavailable")
                }
                before = live
            }
            guard before.fiveHourRemaining > 0, before.weeklyRemaining > 0 else {
                return .init(status: "skipped", reason: "quota_exhausted", before: before)
            }
            guard before.fiveHourRemaining == 1 || (before.resetAt ?? .distantPast) <= before.sampledAt else {
                return .init(status: "skipped", reason: "window_already_active", before: before)
            }
            let models = try await withPreflightRetry(attempts: 2, initialDelay: .milliseconds(1500)) {
                try checkLogin()
                let output = try await AntigravityQuotaCLI.run(
                    executable, arguments: ["models"], deadline: .now.advanced(by: .seconds(20))
                )
                guard output.exitCode == 0 else {
                    throw AntigravityQuotaCLI.classifyFailure(stdout: output.stdout, stderr: output.stderr)
                }
                return output
            }
            let listed = String(decoding: models.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).contains {
                $0.split(whereSeparator: \.isWhitespace).first == Substring(model)
            }
            try checkLogin()
            guard listed else { return .init(status: "skipped", reason: "model_unavailable", before: before) }
            if preview { return .init(status: "ready", before: before) }

            let workspace = FileManager.default.temporaryDirectory
                .appendingPathComponent("limitArc-agy-wake-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: workspace) }
            try checkLogin()
            let started = Date()
            var result = await request(executable, workspace: workspace, model: model)
            let finished = Date()
            result.before = before
            result.requestStartedAt = started
            result.requestFinishedAt = finished
            if result.status == "succeeded" {
                func verificationSample() async throws -> AntigravityWakeSample? {
                    do { return try await liveSample(attempts: 2, initialDelay: .seconds(1)) }
                    catch is LoginChanged { throw LoginChanged() }
                    catch let error as AntigravityQuotaError where error == .providerRestricted || error == .rateLimited {
                        throw error
                    }
                    catch { return nil }
                }
                do {
                    result.firstAfter = try await verificationSample()
                    try await Task.sleep(for: .seconds(4))
                    result.after = try await verificationSample()
                } catch is LoginChanged {
                    result.reason = "login_changed"
                } catch let error as AntigravityQuotaError {
                    result.reason = reason(for: error)
                }
                if let first = result.firstAfter, let after = result.after {
                    result.window = after.windowChange(from: before, confirmedBy: first,
                                                       requestStartedAt: started, requestFinishedAt: finished)
                }
            }
            return result
        } catch AntigravityQuotaError.commandFailed {
            return .init(status: "skipped", reason: "model_list_failed")
        } catch {
            return .init(status: "skipped", reason: reason(for: error))
        }
    }

    private static func request(_ executable: URL, workspace: URL, model: String) async -> AntigravityWakeResult {
        let arguments = ["--print", "Reply with exactly OK. Do not use any tools.",
                         "--model", model, "--output-format", "stream-json", "--print-timeout", "40s",
                         "--disable-slash-commands", "--settings", settings]
        do {
            let output = try await AntigravityQuotaCLI.run(executable, arguments: arguments,
                                                           deadline: .now.advanced(by: .seconds(45)),
                                                           cwd: workspace)
            let parsed = interpret(output.stdout, exitCode: output.exitCode, model: model)
            if output.exitCode != 0, parsed.status == "unknown" {
                let classified = AntigravityQuotaCLI.classifyFailure(stdout: output.stdout, stderr: output.stderr)
                if classified == .authenticationRequired || classified == .providerRestricted || classified == .rateLimited {
                    return .init(status: classified == .authenticationRequired ? "unknown" : "failed",
                                 reason: reason(for: classified), attempted: true)
                }
            }
            return parsed
        } catch {
            let refusal = (error as? AntigravityQuotaError) == .providerRestricted
                || (error as? AntigravityQuotaError) == .rateLimited
            return .init(status: refusal ? "failed" : "unknown",
                         reason: reason(for: error), attempted: true)
        }
    }

    static func interpret(_ data: Data, exitCode: Int32, model: String) -> AntigravityWakeResult {
        var initialModel: String?
        var terminal: [String: Any]?
        for line in data.split(separator: 10) {
            guard let payload = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                return .init(status: "unknown", reason: "invalid_stream", attempted: true)
            }
            switch payload["event"] as? String {
            case "init":
                initialModel = (payload["init"] as? [String: Any])?["model"] as? String
            case "step_update":
                let step = payload["step_update"] as? [String: Any]
                if let type = step?["step_type"] as? String, type.hasPrefix("tool") {
                    return .init(status: "failed", reason: "unexpected_tool_step", attempted: true)
                }
            case "result":
                guard terminal == nil else { return .init(status: "unknown", reason: "invalid_stream", attempted: true) }
                terminal = payload["result"] as? [String: Any]
            default: continue
            }
        }
        if terminal?["status"] as? String == "ERROR" {
            if let details = terminal, let encoded = try? JSONSerialization.data(withJSONObject: details),
               let error = AntigravityRequestGuard.diagnosticError(in: encoded) {
                return .init(status: "failed", reason: reason(for: error), attempted: true)
            }
            if exitCode > 0 { return .init(status: "failed", reason: "request_failed", attempted: true) }
        }
        let reply = (terminal?["response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard exitCode == 0, initialModel == model, terminal?["status"] as? String == "SUCCESS",
              terminal?["num_turns"] as? Int == 1,
              reply == "OK" || reply == "OK." else {
            return .init(status: "unknown", reason: "completion_unverified", attempted: true)
        }
        return .init(status: "succeeded", attempted: true)
    }

    static func reason(for error: Error) -> String {
        switch error {
        case is LoginChanged: return "login_changed"
        case AntigravityQuotaError.authenticationRequired: return "authentication_required"
        case AntigravityQuotaError.accessDenied: return "access_denied"
        case AntigravityQuotaError.providerRestricted: return "provider_restricted"
        case AntigravityQuotaError.rateLimited: return "rate_limited"
        case AntigravityQuotaError.requestInProgress: return "request_in_progress"
        case AntigravityQuotaError.protectionUnavailable: return "protection_unavailable"
        case AntigravityQuotaError.unsupportedVersion: return "unsupported_agy_version"
        case AntigravityQuotaError.executableUnavailable: return "agy_unavailable"
        case AntigravityQuotaError.timedOut: return "timeout"
        case is URLError: return "network_error"
        default: return "preflight_failed"
        }
    }
}

#if !ANTIGRAVITY_WAKE_TESTING
@main
struct AntigravityWakeCommand {
    static func main() async {
        umask(0o077)
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 5, ["preview", "run", "protection"].contains(arguments[0]),
              let pool = AntigravityWakePool(rawValue: arguments[3]) else { return }
        let action = arguments[0]
        let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let id = arguments[2]
        let model = arguments[4]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let requestGuard = AntigravityRequestGuard.activeSession(root: root)
            if action == "protection" {
                let live = try requestGuard.resolved()
                if try live.isRestricted() { throw AntigravityQuotaError.providerRestricted }
                if let until = try live.rateLimitUntil(), until > Date() { throw AntigravityQuotaError.rateLimited }
                print(#"{"status":"ready"}"#)
                return
            }
            let cacheURL = antigravityQuotaCacheURL(root: root, accountID: id)
            let result = await AntigravityWake.check(id: id, pool: pool, model: model,
                                                    preview: action == "preview",
                                                    quotaCacheURL: cacheURL, requestGuard: requestGuard,
                                                    loginRevision: { SecurityCLIKeychainBridge().quotaLoginRevision() })
            let output = try encoder.encode(result)
            print(String(decoding: output, as: UTF8.self))
        } catch {
            let result = AntigravityWakeResult(status: "skipped", reason: AntigravityWake.reason(for: error))
            if let output = try? encoder.encode(result) { print(String(decoding: output, as: UTF8.self)) }
        }
    }
}
#endif
