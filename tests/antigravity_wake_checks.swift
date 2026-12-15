import Foundation

private final class WakeTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    var value: Int { lock.withLock { count } }
}

@main
struct AntigravityWakeChecks {
    private struct TestLogin: AntigravityKeychainAccessing {
        let revision: String
        func quotaLoginRevision() -> String? { revision }
        func readCredential() throws -> String? { fatalError("Protection must only inspect login metadata") }
        func writeCredential(_ blob: String) throws { fatalError("Unexpected credential change") }
        func removeCredential() throws { fatalError("Unexpected credential change") }
    }

    private static func checkSharedProtection(root: URL) async throws {
        let file = root.appendingPathComponent(".local/antigravity-accounts/profiles.json")
        func select(_ id: String) throws {
            let record: [String: Any] = ["activeProfileID": id, "activeLoginRevision": id,
                                         "profiles": [["id": "A"], ["id": "B"]]]
            try writePrivateAntigravityFile(JSONSerialization.data(withJSONObject: record), to: file)
        }
        try select("A")
        let menu = AntigravityRequestGuard.activeSession(root: root, keychain: TestLogin(revision: "A"))
        let wake = AntigravityRequestGuard.activeSession(root: root, keychain: TestLogin(revision: "A"))
        do {
            let _: Bool = try await menu.perform { throw AntigravityQuotaError.providerRestricted }
            preconditionFailure("The refusal must propagate")
        } catch AntigravityQuotaError.providerRestricted {}
        let skipped = await AntigravityWake.check(pool: .gemini, model: "gemini-example", preview: true, requestGuard: wake)
        precondition(skipped.reason == "provider_restricted" && !skipped.attempted)
        let unverified = AntigravityRequestGuard.activeSession(root: root, keychain: TestLogin(revision: "external"))
        do {
            let _: Bool = try await unverified.perform(recovery: true) { preconditionFailure("Cannot clear another login's restriction") }
        } catch AntigravityQuotaError.providerRestricted {}
        _ = try await menu.perform(recovery: true) { true }
        do {
            let _: Bool = try await wake.perform { throw AntigravityQuotaError.rateLimited }
        } catch AntigravityQuotaError.rateLimited {}
        let state = await GoogleAntigravityQuotaProvider(requestGuard: menu).state()
        precondition(state.lastError == .rateLimited && state.retryAt != nil)
        try select("B")
        let other = AntigravityRequestGuard.activeSession(root: root, keychain: TestLogin(revision: "B"))
        _ = try await other.perform {
            do {
                _ = try AntigravityRequestGuard.lockActiveSession(root: root)
                preconditionFailure("The active login cannot switch during a request")
            } catch AntigravityQuotaError.requestInProgress {}
            return true
        }
    }

    static func main() async throws {
        let model = "gemini-example"
        let begin = #"{"event":"init","init":{"model":"gemini-example"}}"#
        let end = #"{"event":"result","result":{"status":"SUCCESS","num_turns":1,"response":"OK\n"}}"#
        let endDot = #"{"event":"result","result":{"status":"SUCCESS","num_turns":1,"response":"OK.\n"}}"#
        let complete = Data([begin, end].joined(separator: "\n").utf8)
        let completeDot = Data([begin, endDot].joined(separator: "\n").utf8)
        precondition(AntigravityWake.interpret(complete, exitCode: 0, model: model).status == "succeeded")
        precondition(AntigravityWake.interpret(completeDot, exitCode: 0, model: model).status == "succeeded")
        precondition(AntigravityWake.interpret(complete, exitCode: 0, model: "other-model").status == "unknown")
        precondition(AntigravityWake.interpret(Data(begin.utf8), exitCode: 0, model: model).status == "unknown")
        let tool = #"{"event":"step_update","step_update":{"step_type":"tool"}}"#
        let attemptedTool = Data([begin, tool, end].joined(separator: "\n").utf8)
        precondition(AntigravityWake.interpret(attemptedTool, exitCode: 0, model: model).status == "failed")
        let refused = #"{"event":"result","result":{"status":"ERROR","code":403,"reason":"TOS_VIOLATION"}}"#
        let refusal = AntigravityWake.interpret(Data(refused.utf8), exitCode: 0, model: model)
        precondition(refusal.reason == "provider_restricted" && refusal.attempted)
        precondition(!AntigravityWake.isTransientPreflightError(AntigravityQuotaError.providerRestricted))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await checkSharedProtection(root: directory)
        let protection = AntigravityRequestGuard(directory: directory, accountID: "A")
        _ = try await protection.perform(requestError: { $0.reason == "provider_restricted" ? .providerRestricted : nil }) { refusal }
        let blocked = await AntigravityWake.check(id: "A", pool: .gemini,
                                                  model: model, preview: false, requestGuard: protection)
        precondition(blocked.status == "skipped" && blocked.reason == "provider_restricted" && !blocked.attempted)
        let limited = #"{"event":"result","result":{"status":"ERROR","code":429,"reason":"RESOURCE_EXHAUSTED"}}"#
        let limitedResult = AntigravityWake.interpret(Data(limited.utf8), exitCode: 0, model: model)
        precondition(limitedResult.reason == "rate_limited" && limitedResult.attempted)
        precondition(!AntigravityWake.isTransientPreflightError(AntigravityQuotaError.rateLimited))
        let cooldown = AntigravityRequestGuard(directory: directory, accountID: "B")
        _ = try await cooldown.perform(requestError: { $0.reason == "rate_limited" ? .rateLimited : nil }) { limitedResult }
        let cooling = await AntigravityWake.check(id: "B", pool: .gemini,
                                                  model: model, preview: false, requestGuard: cooldown)
        precondition(cooling.status == "skipped" && cooling.reason == "rate_limited" && !cooling.attempted)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let finish = start.addingTimeInterval(5)
        let before = AntigravityWakeSample(sampledAt: start.addingTimeInterval(-2), fiveHourRemaining: 1,
                                           weeklyRemaining: 1, resetAt: start.addingTimeInterval(17998))
        let first = AntigravityWakeSample(sampledAt: finish, fiveHourRemaining: 0.99, weeklyRemaining: 0.999,
                                          resetAt: start.addingTimeInterval(18000))
        let after = AntigravityWakeSample(sampledAt: finish.addingTimeInterval(4), fiveHourRemaining: 0.99,
                                          weeklyRemaining: 0.999, resetAt: first.resetAt)
        precondition(after.windowChange(from: before, confirmedBy: first, requestStartedAt: start,
                                        requestFinishedAt: finish) == "advanced")
        // Verify Google's 4.5-hour anchored window is also recognized as advanced.
        let fourHalfReset = start.addingTimeInterval(4.5 * 3600 - 2)
        let fourHalfBefore = AntigravityWakeSample(sampledAt: start.addingTimeInterval(-2), fiveHourRemaining: 1,
                                                   weeklyRemaining: 0.99, resetAt: fourHalfReset)
        let fourHalfFirst = AntigravityWakeSample(sampledAt: finish, fiveHourRemaining: 0.989,
                                                  weeklyRemaining: 0.989, resetAt: fourHalfReset)
        let fourHalfAfter = AntigravityWakeSample(sampledAt: finish.addingTimeInterval(4), fiveHourRemaining: 0.989,
                                                  weeklyRemaining: 0.989, resetAt: fourHalfReset)
        precondition(fourHalfAfter.windowChange(from: fourHalfBefore, confirmedBy: fourHalfFirst,
                                                requestStartedAt: start, requestFinishedAt: finish) == "advanced")

        let projected = AntigravityWakeSample(sampledAt: after.sampledAt, fiveHourRemaining: 1, weeklyRemaining: 1,
                                              resetAt: finish.addingTimeInterval(18004))
        precondition(projected.windowChange(from: before, confirmedBy: first, requestStartedAt: start,
                                            requestFinishedAt: finish) == "unverified")
        let unrelated = AntigravityWakeSample(sampledAt: after.sampledAt, fiveHourRemaining: 0.99, weeklyRemaining: 0.999,
                                              resetAt: start.addingTimeInterval(17500))
        precondition(unrelated.windowChange(from: before, confirmedBy: unrelated, requestStartedAt: start,
                                            requestFinishedAt: finish) == "unverified")

        // Verify transient preflight errors retry up to attempts while auth errors fail fast.
        let transientCounter = WakeTestCounter()
        let recovered = try await AntigravityWake.withPreflightRetry(attempts: 3, initialDelay: .milliseconds(5)) {
            if transientCounter.increment() < 3 {
                throw AntigravityQuotaError.timedOut
            }
            return "ok"
        }
        precondition(recovered == "ok" && transientCounter.value == 3)

        let authCounter = WakeTestCounter()
        do {
            _ = try await AntigravityWake.withPreflightRetry(attempts: 3, initialDelay: .milliseconds(5)) {
                _ = authCounter.increment()
                throw AntigravityQuotaError.authenticationRequired
            }
            preconditionFailure("Authentication error must not be retried")
        } catch AntigravityQuotaError.authenticationRequired {
            precondition(authCounter.value == 1)
        }

        // Verify sibling-pool preflight cache reuse guards age, account ID, and token expiry margin.
        let groupID = AntigravityQuotaGroup.ID(name: "Claude and GPT models", occurrence: 0)
        let bucketFive = AntigravityQuotaBucket(id: .init(group: groupID, bucketID: "3p-5h", occurrence: 0),
                                                 name: "5h", window: "5h", remainingFraction: 1.0,
                                                 resetTime: start.addingTimeInterval(18000))
        let bucketWeek = AntigravityQuotaBucket(id: .init(group: groupID, bucketID: "3p-weekly", occurrence: 0),
                                                 name: "weekly", window: "weekly", remainingFraction: 0.5, resetTime: nil)
        let snapshot = AntigravityQuotaSnapshot(
            accountID: "acct-1",
            groups: [.init(id: groupID, name: "Claude and GPT models", description: nil, buckets: [bucketFive, bucketWeek])],
            fetchedAt: start, loginRevision: "login-1"
        )
        let freshReuse = AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", loginRevision: "login-1", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        )
        precondition(freshReuse?.fiveHourRemaining == 1.0 && freshReuse?.weeklyRemaining == 0.5)
        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-2", loginRevision: "login-1", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        ) == nil)
        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", loginRevision: "login-1", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(60)
        ) == nil)

        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", loginRevision: "changed", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        ) == nil)
        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", loginRevision: nil, pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        ) == nil)

        // Verify single-session preview and run through a mock agy CLI script.
        let mockDir = directory.appendingPathComponent("mock-agy", isDirectory: true)
        try FileManager.default.createDirectory(at: mockDir, withIntermediateDirectories: true)
        let mockCLI = mockDir.appendingPathComponent("agy")
        try #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        root = pathlib.Path(__file__).parent
        args = sys.argv[1:]
        if (root / 'switch-during').exists() and (root / 'switch-during').read_text() == args[0]:
            (root / 'login').write_text('changed')
        if args == ['--version']:
            print((root / 'version').read_text().strip())
            sys.exit(0)
        if '-p' in args:
            (root / 'legacy-p').write_text('1')
            sys.exit(98)
        if args == ['models']:
            with (root / 'models-calls').open('a') as log:
                print('models', file=log)
            if (root / 'auth-error').exists():
                print('Error: not signed in; run `agy` to sign in first', file=sys.stderr)
                sys.exit(1)
            if (root / 'models-503-auth').exists():
                print('Error: authentication failed: Post "https://oauth2.googleapis.com/token": Service Unavailable\nAuthentication required', file=sys.stderr)
                sys.exit(1)
            print('gemini-3.8-flash-medium  Gemini 3.8 Flash')
            sys.exit(0)
        if args == ['usage', '--output-format', 'json']:
            with (root / 'usage-calls').open('a') as log:
                print('usage', file=log)
            if (root / 'usage-503-auth').exists():
                print('You are not logged into Antigravity.', flush=True)
                print('Post "https://oauth2.googleapis.com/token": Service Unavailable', file=sys.stderr)
                sys.exit(1)
            frac = 0.99 if (root / 'ran').exists() else 1.0
            print(json.dumps({'status': 'SUCCESS', 'command': {'name': 'usage', 'data': {'groups': [{
                'name': 'Gemini Models',
                'buckets': [
                    {'id': 'gemini-5h', 'window': '5h', 'remaining_fraction': frac, 'reset_time': '2030-01-01T05:00:00Z'},
                    {'id': 'gemini-weekly', 'window': 'weekly', 'remaining_fraction': 1.0, 'reset_time': '2030-01-08T00:00:00Z'},
                ],
            }]}}}))
            sys.exit(0)
        if args[0] == '--print':
            with (root / 'print-calls').open('a') as log:
                print('print', file=log)
            (root / 'ran').write_text('1')
            print('{"event":"init","init":{"model":"gemini-3.8-flash-medium"}}')
            print('{"event":"result","result":{"status":"SUCCESS","num_turns":1,"response":"OK"}}')
            sys.exit(0)
        sys.exit(2)
        """#.write(to: mockCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockCLI.path)
        let cacheURL = mockDir.appendingPathComponent("current.json")

        // Outdated CLI (< 1.5.22) must abort before usage, models, or --print.
        try "1.5.21\n".write(to: mockDir.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        let oldWake = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(oldWake.status == "skipped" && oldWake.reason == "unsupported_agy_version" && !oldWake.attempted)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("usage-calls").path))
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("models-calls").path))
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("legacy-p").path))

        // Upgrade to 1.5.22: preview uses `agy usage --output-format json` (zero -p /usage calls).
        try "1.5.22\n".write(to: mockDir.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        let quotaCache = AntigravityQuotaCache(url: cacheURL)
        let previousEmail = "preview@example.invalid"
        try quotaCache.save(.init(accountID: "current", groups: [], fetchedAt: .distantPast,
                                  loginRevision: "login-1",
                                  cliIdentity: AntigravityQuotaCLI.identityHash(forEmail: previousEmail),
                                  accountEmail: previousEmail))
        let previewOK = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: true,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(previewOK.status == "ready" && previewOK.before?.fiveHourRemaining == 1.0)
        precondition(quotaCache.load()?.accountEmail == previousEmail)
        let reopened = GoogleAntigravityQuotaProvider(cacheURL: cacheURL, accountID: "current")
        precondition(reopened.initialState.snapshot?.accountEmail == previousEmail)
        let switched = await AntigravityWake.check(
            id: "current", pool: .gemini, model: "gemini-3.8-flash-medium", preview: true,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "other-login" }
        )
        precondition(switched.status == "ready" && quotaCache.load()?.accountEmail == nil)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("legacy-p").path))

        // The official client can replace the live login independently of LimitArc's lock.
        // Cover a fresh read and a cached preflight, and ensure neither dispatches a prompt.
        let loginFile = mockDir.appendingPathComponent("login")
        let switchFile = mockDir.appendingPathComponent("switch-during")
        let readLogin: @Sendable () -> String? = { try? String(contentsOf: loginFile, encoding: .utf8) }
        let cachedBeforeChange = quotaCache.load()
        for (command, login) in [("usage", "new-login"), ("models", "other-login")] {
            try login.write(to: loginFile, atomically: true, encoding: .utf8)
            try command.write(to: switchFile, atomically: true, encoding: .utf8)
            let aborted = await AntigravityWake.check(
                pool: .gemini, model: "gemini-3.8-flash-medium", preview: false,
                executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: readLogin
            )
            precondition(readLogin() == "changed" && aborted.status == "skipped")
            precondition(aborted.reason == "login_changed" && !aborted.attempted)
            precondition(quotaCache.load() == cachedBeforeChange)
            precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        }
        try FileManager.default.removeItem(at: switchFile)
        let usageCalls = mockDir.appendingPathComponent("usage-calls")
        let callsBefore = try Data(contentsOf: usageCalls)
        for revision: String? in [nil, ""] {
            let unavailable = await AntigravityWake.check(
                pool: .gemini, model: "gemini-3.8-flash-medium", preview: false,
                executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { revision }
            )
            precondition(unavailable.reason == "protection_unavailable" && !unavailable.attempted)
        }
        let callsAfter = try Data(contentsOf: usageCalls)
        precondition(callsAfter == callsBefore && !FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        precondition(quotaCache.load() == cachedBeforeChange)

        // Even when a fresh (<45s) quota snapshot is reused, live `agy models` must block `--print` on sign-out or 503.
        try Data("1".utf8).write(to: mockDir.appendingPathComponent("auth-error"))
        let runBlockedByAuth = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(runBlockedByAuth.status == "skipped" && runBlockedByAuth.reason == "authentication_required" && !runBlockedByAuth.attempted)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        try FileManager.default.removeItem(at: mockDir.appendingPathComponent("auth-error"))

        try Data("1".utf8).write(to: mockDir.appendingPathComponent("models-503-auth"))
        let runBlockedBy503 = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(runBlockedBy503.status == "skipped" && runBlockedBy503.reason == "model_list_failed" && !runBlockedBy503.attempted)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        try FileManager.default.removeItem(at: mockDir.appendingPathComponent("models-503-auth"))

        // Uncached usage 503 + login text classifies as quota_unavailable and never reaches models or --print.
        try FileManager.default.removeItem(at: cacheURL)
        try Data("1".utf8).write(to: mockDir.appendingPathComponent("usage-503-auth"))
        let usage503 = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(usage503.status == "skipped" && usage503.reason == "quota_unavailable" && !usage503.attempted)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("print-calls").path))
        try FileManager.default.removeItem(at: mockDir.appendingPathComponent("usage-503-auth"))

        let executed = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: { "login-1" }
        )
        precondition(executed.status == "succeeded" && executed.attempted && executed.after?.fiveHourRemaining == 0.99)
        precondition(!FileManager.default.fileExists(atPath: mockDir.appendingPathComponent("legacy-p").path))

        // A change while the model is running must not validate the original request
        // using a second account's quota or schedule another attempt.
        try FileManager.default.removeItem(at: mockDir.appendingPathComponent("ran"))
        try "login-2".write(to: loginFile, atomically: true, encoding: .utf8)
        try "--print".write(to: switchFile, atomically: true, encoding: .utf8)
        let changedAfterDispatch = await AntigravityWake.check(
            pool: .gemini, model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL, loginRevision: readLogin
        )
        precondition(changedAfterDispatch.attempted && changedAfterDispatch.reason == "login_changed")
        precondition(changedAfterDispatch.window == "unverified" && changedAfterDispatch.firstAfter == nil)
        precondition(quotaCache.load()?.loginRevision == "login-2" && readLogin() == "changed")

        print("Antigravity wake checks passed: pinned completion, tool rejection, stable/4.5h reset, preflight retry, sibling cache reuse, and moving estimate.")
    }
}
