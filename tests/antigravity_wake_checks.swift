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
            fetchedAt: start
        )
        let freshReuse = AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        )
        precondition(freshReuse?.fiveHourRemaining == 1.0 && freshReuse?.weeklyRemaining == 0.5)
        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-2", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(20)
        ) == nil)
        precondition(AntigravityWake.reusablePreflightSample(
            from: snapshot, accountID: "acct-1", pool: .claudeGPT,
            maxAge: 45, now: start.addingTimeInterval(60)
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
        if args == ['--version']:
            print('1.5.20')
            sys.exit(0)
        if args == ['models']:
            if (root / 'auth-error').exists():
                print('Authentication required. Please sign in.', file=sys.stderr)
                sys.exit(1)
            print('gemini-3.8-flash-medium  Gemini 3.8 Flash')
            sys.exit(0)
        if args[:2] == ['-p', '/usage']:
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
            (root / 'ran').write_text('1')
            print('{"event":"init","init":{"model":"gemini-3.8-flash-medium"}}')
            print('{"event":"result","result":{"status":"SUCCESS","num_turns":1,"response":"OK"}}')
            sys.exit(0)
        sys.exit(2)
        """#.write(to: mockCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockCLI.path)
        let cacheURL = mockDir.appendingPathComponent("current.json")
        let previewOK = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: true,
            executableURL: mockCLI, quotaCacheURL: cacheURL
        )
        precondition(previewOK.status == "ready" && previewOK.before?.fiveHourRemaining == 1.0)
        try Data("1".utf8).write(to: mockDir.appendingPathComponent("auth-error"))
        let previewAuth = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: true,
            executableURL: mockCLI, quotaCacheURL: cacheURL
        )
        precondition(previewAuth.status == "skipped" && previewAuth.reason == "authentication_required")
        try FileManager.default.removeItem(at: mockDir.appendingPathComponent("auth-error"))
        let executed = await AntigravityWake.check(
            id: AntigravityQuotaSnapshot.currentAccountID, pool: .gemini,
            model: "gemini-3.8-flash-medium", preview: false,
            executableURL: mockCLI, quotaCacheURL: cacheURL
        )
        precondition(executed.status == "succeeded" && executed.attempted && executed.after?.fiveHourRemaining == 0.99)

        print("Antigravity wake checks passed: pinned completion, tool rejection, stable/4.5h reset, preflight retry, sibling cache reuse, and moving estimate.")
    }
}
