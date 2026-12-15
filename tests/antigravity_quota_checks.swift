import Darwin
import Foundation

private let fixture = """
{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
  {"name":"Group A","description":"Example","buckets":[
    {"id":"standard","name":"Window A","window":"  Provider window text  ","remaining_fraction":0.625,"reset_time":"2026-11-21T15:30:00+08:00"},
    {"id":"weekly","window":"Other window","remaining_fraction":0,"reset_time":"2026-11-21T07:30:00.125Z"}
  ]},
  {"name":"Group B","buckets":[{"id":"standard","remaining_fraction":1}]}
]}}}
"""

private func usage(_ groups: String) -> Data {
    Data("{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":{\"groups\":\(groups)}}}".utf8)
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private struct MockCLI {
    let directory: URL
    var executable: URL { directory.appendingPathComponent("mock agy") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = #"""
        #!/usr/bin/python3
        import os, pathlib, signal, sys, time

        root = pathlib.Path(__file__).parent
        if sys.argv[1:] == ['--version']:
            with (root / 'version_invocations').open('a') as log:
                print(os.getpid(), file=log)
            print((root / 'version').read_text())
            sys.exit(0)
        if '-p' in sys.argv[1:]:
            (root / 'legacy_p_called').write_text('1')
            sys.exit(98)
        args = sys.argv[1:]
        if args[:1] == ['--log-file']:
            log = pathlib.Path(args[1])
            assert log.parent.stat().st_mode & 0o777 == 0o700
            (root / 'log_path').write_text(str(log))
            log.write_text((root / 'cli_log').read_text())
            args = args[2:]
        expected = ['usage', '--output-format', 'json']
        if args != expected or sys.stdin.read():
            sys.exit(99)
        mode = (root / 'mode').read_text()
        if mode in ('hang', 'hang_auth', 'hang_503_auth'):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        with (root / 'invocations').open('a') as log:
            print(os.getpid(), file=log)
        if mode == 'hang':
            time.sleep(30)
        if mode == 'hang_auth':
            print('Authentication required. Please visit the URL to log in:\n  https://accounts.google.com/o/oauth2/auth\nWaiting for authentication (timeout 60s)...', file=sys.stderr, flush=True)
            time.sleep(30)
        if mode == 'hang_503_auth':
            print('Post "https://oauth2.googleapis.com/token": Service Unavailable\nAuthentication required. Please visit the URL to log in:', file=sys.stderr, flush=True)
            time.sleep(30)
        if mode == 'gate':
            while not (root / 'release').exists():
                time.sleep(0.01)
        if mode == 'auth':
            print('Error: not signed in; run `agy` to sign in first', file=sys.stderr)
            sys.exit(1)
        if mode == 'mixed_503_auth':
            print('You are not logged into Antigravity.', flush=True)
            print('Error: authentication failed: Post "https://oauth2.googleapis.com/token": Service Unavailable', file=sys.stderr)
            sys.exit(1)
        if mode == 'mixed_eof_auth':
            print('Error: authentication failed: Post "https://oauth2.googleapis.com/token": EOF\nPlease sign in.', file=sys.stderr)
            sys.exit(1)
        if mode == 'mixed_timeout_auth':
            print('Error: timed out waiting for authentication\nYou are not logged into Antigravity.', file=sys.stderr)
            sys.exit(1)
        if mode == 'restricted':
            print('HTTP 403: PERMISSION_DENIED (TOS_VIOLATION)', file=sys.stderr)
            sys.exit(1)
        if mode == 'network':
            print('Network connection reset', file=sys.stderr)
            sys.exit(1)
        print('diagnostic on stderr', file=sys.stderr)
        print((root / 'response').read_text())
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try write("1.5.22", to: "version")
        try write(fixture, to: "response")
        try write("success", to: "mode")
    }

    func write(_ value: String, to name: String) throws {
        try value.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func replaceExecutableWithUpgradeScript(version: String) throws {
        let upgraded = executable
        let script = try String(contentsOf: upgraded, encoding: .utf8) + "\n# upgraded to \(version)\n"
        let staged = directory.appendingPathComponent("mock-agy-\(UUID().uuidString)")
        try script.write(to: staged, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path)
        try write(version, to: "version")
        _ = try FileManager.default.replaceItemAt(upgraded, withItemAt: staged)
    }

    var pids: [Int32] {
        let contents = try? String(contentsOf: directory.appendingPathComponent("invocations"), encoding: .utf8)
        return contents?.split(separator: "\n").compactMap { Int32($0) } ?? []
    }

    var versionPids: [Int32] {
        let contents = try? String(contentsOf: directory.appendingPathComponent("version_invocations"), encoding: .utf8)
        return contents?.split(separator: "\n").compactMap { Int32($0) } ?? []
    }

    var legacyPCalled: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("legacy_p_called").path)
    }

    func waitForRead(after previousCount: Int = 0) async throws -> Int32 {
        for _ in 0..<1_000 {
            let calls = pids
            if calls.count > previousCount, let pid = calls.last { return pid }
            try await Task.sleep(for: .milliseconds(10))
        }
        fatalError("Mock quota command did not start")
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private func checkRestrictionGuard() async throws {
    for detail in ["TOS_VIOLATION", "PERMISSION_DENIED", "account disabled", "ACCOUNT_DISABLED"] {
        let body = Data(detail.utf8)
        assert(AntigravityRequestGuard.refusal(in: body, statusCode: 403))
        assert(!AntigravityRequestGuard.refusal(in: body, statusCode: 401))
        assert(!AntigravityRequestGuard.refusal(in: body))
    }
    assert(!AntigravityRequestGuard.refusal(in: Data("HTTP 403 forbidden".utf8)))

    let mock = try MockCLI()
    defer { mock.remove() }
    let directory = mock.directory.appendingPathComponent("restrictions")
    let restriction = AntigravityRequestGuard(directory: directory, accountID: "A")
    let cli = AntigravityQuotaCLI(executableURL: mock.executable, timeout: .seconds(5))
    let read: @Sendable () async throws -> AntigravityQuotaRead = {
        AntigravityQuotaRead(groups: try await cli.read())
    }
    func provider() -> GoogleAntigravityQuotaProvider {
        GoogleAntigravityQuotaProvider(accountID: "A", reader: read,
                                       requestGuard: restriction)
    }
    try mock.write("restricted", to: "mode")
    let initial = await provider().refresh()
    assert(initial.lastError == .providerRestricted && mock.pids.count == 1)
    let restarted = provider()
    let blocked = await restarted.refresh(force: true)
    assert(blocked.lastError == .providerRestricted && mock.pids.count == 1)
    let sibling = AntigravityRequestGuard(directory: directory, accountID: "B")
    let siblingRestricted = try sibling.isRestricted()
    assert(!siblingRestricted)
    try mock.write("network", to: "mode")
    let failedRecovery = await restarted.refresh(recovery: true)
    assert(failedRecovery.lastError == .providerRestricted && mock.pids.count == 2)
    let stillBlocked = try restriction.isRestricted()
    assert(stillBlocked)
    try mock.write("success", to: "mode")
    let success = await restarted.refresh(recovery: true)
    assert(success.status == .success && mock.pids.count == 3)
    let markerCleared = try restriction.isRestricted()
    assert(!markerCleared)

    try mock.write("gate", to: "mode")
    let inFlight = Task { try await restriction.perform { try await read() } }
    _ = try await mock.waitForRead(after: 3)
    do {
        _ = try await restriction.perform { try await read() }
        assertionFailure("A competing request must skip while the account lock is held")
    } catch AntigravityQuotaError.requestInProgress { }
    try mock.write("", to: "release")
    _ = try await inFlight.value
    assert(mock.pids.count == 4)
}

private func checkRateLimitCooldown() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    for message in ["HTTP 429", #"{"code":429}"#, "RESOURCE_EXHAUSTED", "Rate limit exceeded"] {
        assert(AntigravityRequestGuard.diagnosticError(in: Data(message.utf8)) == .rateLimited)
    }
    assert(AntigravityRequestGuard.diagnosticError(in: Data("agy v1.4.429".utf8)) == nil)
    let protection = AntigravityRequestGuard(directory: mock.directory, accountID: "A")
    let started = Date()
    do {
        let _: Bool = try await protection.perform { throw AntigravityQuotaError.rateLimited }
        assertionFailure("429 should persist a cooldown")
    } catch AntigravityQuotaError.rateLimited {}
    let until = try protection.rateLimitUntil()!
    assert(until >= started.addingTimeInterval(1800) && until <= Date().addingTimeInterval(1800))
    let peer = AntigravityRequestGuard(directory: mock.directory, accountID: "B")
    let peerDeadline = try peer.rateLimitUntil()
    assert(peerDeadline == nil)

    let provider = GoogleAntigravityQuotaProvider(executableURL: mock.executable, accountID: "A", requestGuard: protection)
    let blocked = await provider.refresh(force: true)
    assert(blocked.lastError == .rateLimited && blocked.retryAt == until && mock.pids.isEmpty)
    do {
        _ = try await protection.perform(recovery: true) {
            assertionFailure("Even explicit recovery must respect an active 429 cooldown")
            return true
        }
        assertionFailure("The shared guard should block recovery")
    } catch AntigravityQuotaError.rateLimited {}
    let unchanged = try protection.rateLimitUntil()
    assert(unchanged == until)

    let expired = Date().addingTimeInterval(-1).timeIntervalSince1970
    try mock.write(String(expired), to: "41.retry-at")
    let resumed = await provider.refresh()
    assert(resumed.status == .success && mock.pids.count == 1)
}

private func checkManualRefreshCooldown() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    let clock = TestClock()
    let provider = GoogleAntigravityQuotaProvider(executableURL: mock.executable, now: clock.now)
    let first = await provider.refresh(force: true)
    clock.advance(29)
    let blocked = await provider.refresh(force: true)
    assert(blocked == first || blocked.snapshot == first.snapshot)
    assert(mock.pids.count == 1)
    clock.advance(1)
    let refreshed = await provider.refresh(force: true)
    assert(refreshed.snapshot?.fetchedAt == clock.now() && mock.pids.count == 2)
}

private func checkParser() throws {
    let groups = try AntigravityUsageJSON.parse(Data(fixture.utf8))
    assert(groups.map(\.name) == ["Group A", "Group B"] && groups[0].description == "Example")
    let first = groups[0].buckets[0]
    let second = groups[0].buckets[1]
    assert(first.window == "  Provider window text  " && first.remainingPercent == 62.5)
    assert(second.remainingPercent == 0 && groups[1].buckets[0].remainingPercent == 100)
    assert(first.id.bucketID == groups[1].buckets[0].id.bucketID && first.id != groups[1].buckets[0].id)
    let utc = ISO8601DateFormatter().date(from: "2026-11-21T07:30:00Z")!
    assert(first.resetTime == utc && second.resetTime == utc.addingTimeInterval(0.125))
    assert(groups[1].buckets[0].resetTime == nil && groups[1].buckets[0].window == nil)

    let sparse = try AntigravityUsageJSON.parse(usage("""
    [{"name":"A","buckets":[{"id":"same"},{"id":"same","remaining_fraction":2,"reset_time":"unknown"}]},
     {"name":"A","buckets":[{"id":"same"}]}]
    """))
    let buckets = sparse.flatMap(\.buckets)
    assert(Set(buckets.map(\.id)).count == 3 && buckets.allSatisfy { $0.remainingPercent == nil && $0.resetTime == nil })
    let empty = try AntigravityUsageJSON.parse(usage("[]"))
    assert(empty.isEmpty)
    let group = try AntigravityUsageJSON.parse(usage("""
    [{"name":"Gemini","buckets":[
      {"id":"gemini-weekly","window":"weekly"},
      {"id":"week","window":" 7D ","remaining_fraction":0},
      {"id":"fixed","window":"30d","remaining_fraction":0.9},
      {"id":"calendar","window":"monthly","remaining_fraction":0.3},
      {"id":"short","window":"Daily","remaining_fraction":0.2},
      {"id":"other","window":" Custom cycle ","remaining_fraction":1},
      {"id":"named","name":"Query credits","remaining_fraction":0.8},
      {"id":"missing","window":"hourly"}
    ]}]
    """))[0]
    assert(group.primaryBucket("weekly")?.id.bucketID == "week")
    assert(group.primaryBucket("7d")?.remainingPercent == 0)
    assert(group.primaryBucket("30d")?.id.bucketID == "fixed")
    assert(group.primaryBucket("monthly")?.id.bucketID == "calendar")
    assert(group.additionalBuckets.map(\.windowTitle) == ["每月", "每天", "Custom cycle", "Query credits"])
    assert(group.additionalBuckets.map(\.windowKey) == ["monthly", "daily", "custom cycle", nil])
    let withTier = fixture.replacingOccurrences(of: #""groups":"#, with: #""tier_display_name":"Google AI Ultra","groups":"#)
    let ultra = try AntigravityUsageJSON.reading(Data(withTier.utf8))
    assert(ultra.subscriptionTier == "Google AI Ultra" && ultra.groups == groups)

    for invalid in [
        "{}", "{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":{}}}",
        fixture.replacingOccurrences(of: "\"usage\"", with: "\"other\""),
        fixture.replacingOccurrences(of: "SUCCESS", with: "ERROR"),
        String(decoding: usage("[{\"name\":\"A\",\"buckets\":[{}]}]"), as: UTF8.self),
    ] {
        do {
            _ = try AntigravityUsageJSON.parse(Data(invalid.utf8))
            fatalError("Accepted a malformed usage response")
        } catch AntigravityQuotaError.invalidResponse {}
    }
}

private final class RevisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(_ initial: String?) { value = initial }
    func get() -> String? { lock.withLock { value } }
    func set(_ next: String?) { lock.withLock { value = next } }
}

private func checkErrorClassificationSamples() async throws {
    // Mixed network/proxy/timeout + login prompt samples must stay transient (backoff), never pause as signed-out.
    let transientSamples: [(stdout: String, stderr: String, timedOut: Bool, expected: AntigravityQuotaError)] = [
        (
            "You are not logged into Antigravity.",
            #"Error: authentication failed: Post "https://oauth2.googleapis.com/token": Service Unavailable"#,
            false,
            .commandFailed
        ),
        (
            "Authentication required. Please sign in.",
            "HTTP 503 Service Unavailable",
            false,
            .commandFailed
        ),
        (
            "",
            #"token refresh failed: Post "https://oauth2.googleapis.com/token": EOF\nPlease log in."#,
            false,
            .commandFailed
        ),
        (
            "",
            "keyringAuth: timed out after 10s\nYou are not logged into Antigravity.",
            false,
            .commandFailed
        ),
        (
            "not signed in",
            "Error: timed out waiting for authentication",
            false,
            .commandFailed
        ),
        (
            "",
            #"Post "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist": proxyconnect tcp: dial tcp 127.0.0.1:1082: connect: connection refused\nAuthentication required"#,
            false,
            .commandFailed
        ),
        (
            "",
            #"Post "https://oauth2.googleapis.com/token": Service Unavailable\nAuthentication required. Please visit the URL to log in:"#,
            true,
            .timedOut
        ),
    ]
    for sample in transientSamples {
        let actual = AntigravityQuotaCLI.classifyFailure(
            stdout: Data(sample.stdout.utf8),
            stderr: Data(sample.stderr.utf8),
            timedOut: sample.timedOut
        )
        assert(actual == sample.expected, "Expected \(sample.expected) for mixed sample, got \(actual)")
    }

    // Explicit sign-out / revoked credentials without transient network failure must classify as authenticationRequired.
    let authSamples: [(stdout: String, stderr: String, timedOut: Bool)] = [
        ("", "Error: not signed in; run `agy` to sign in first", false),
        ("", "You are not logged into Antigravity.", false),
        ("", #"Error: authentication failed: oauth2: "invalid_grant" "Token has been expired or revoked.""#, false),
        ("", "Authentication required. Please visit the URL to log in:\n  https://accounts.google.com/o/oauth2/auth\nWaiting for authentication (timeout 60s)...", true),
    ]
    for sample in authSamples {
        let actual = AntigravityQuotaCLI.classifyFailure(
            stdout: Data(sample.stdout.utf8),
            stderr: Data(sample.stderr.utf8),
            timedOut: sample.timedOut
        )
        assert(actual == .authenticationRequired, "Expected authenticationRequired, got \(actual)")
    }

    // End-to-end process timeout with mixed 503 + login text vs pure auth prompt.
    let mock = try MockCLI()
    defer { mock.remove() }
    try mock.write("hang_503_auth", to: "mode")
    let mixedTimed = GoogleAntigravityQuotaProvider(executableURL: mock.executable, timeout: .milliseconds(600))
    let mixedResult = await mixedTimed.refresh()
    assert(mixedResult.lastError == .timedOut && mixedResult.status == .failed)

    try mock.write("hang_auth", to: "mode")
    let pureAuthTimed = GoogleAntigravityQuotaProvider(executableURL: mock.executable, timeout: .milliseconds(600))
    let pureAuthResult = await pureAuthTimed.refresh()
    assert(pureAuthResult.lastError == .authenticationRequired && pureAuthResult.status == .authenticationRequired)
}

private func checkCacheAndAuthentication() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    let clock = TestClock()
    let revision = RevisionBox("rev-enrolled")
    let provider = GoogleAntigravityQuotaProvider(
        executableURL: mock.executable,
        loginRevision: { revision.get() },
        verifiedLoginRevision: "rev-enrolled",
        now: clock.now
    )
    let idle = await provider.state()
    assert(idle.status == .idle)
    let fresh = await provider.refresh()
    assert(fresh.status == .success && fresh.snapshot?.fetchedAt == clock.now() && !fresh.isStale)
    assert(fresh.snapshot?.groups.count == 2 && mock.pids.count == 1 && !mock.legacyPCalled)

    // Before the shared 15-minute auto due time, automatic refresh skips even after the 20s staleness threshold.
    clock.advance(19)
    let cached = await provider.refresh()
    assert(cached == fresh && mock.pids.count == 1)
    clock.advance(1)
    let staleState = await provider.state()
    assert(staleState.status == .stale && staleState.isStale)
    let beforeDue = await provider.refresh()
    assert(beforeDue.snapshot == fresh.snapshot && mock.pids.count == 1)

    // At 15 minutes, mixed 503/EOF/timeout + login text must route to backoff (15 -> 30 -> 60 -> 120m), NOT auth pause.
    clock.advance(880)
    try mock.write("mixed_503_auth", to: "mode")
    let fail1 = await provider.refresh()
    assert(fail1.status == .stale && fail1.lastError == .commandFailed && fail1.snapshot == fresh.snapshot && mock.pids.count == 2)
    assert(fail1.retryAt == clock.now().addingTimeInterval(15 * 60))
    let shorterPoll = await provider.nextAutomaticPollDate(interval: 60)
    let longerPoll = await provider.nextAutomaticPollDate(interval: 45 * 60)
    assert(shorterPoll == fail1.retryAt && longerPoll == clock.now().addingTimeInterval(45 * 60))
    _ = await provider.refresh(interval: 60)
    assert(mock.pids.count == 2, "Shortening the interval must respect the current retry deadline")

    // Manual Cmd+R works immediately during auto-backoff (constrained only by its own 30s cooldown & 403/429 guards).
    let manualDuringBackoff = await provider.refresh(force: true)
    assert(manualDuringBackoff.lastError == .commandFailed && mock.pids.count == 3)
    clock.advance(29)
    let manualThrottled = await provider.refresh(force: true)
    assert(manualThrottled.lastError == .commandFailed && mock.pids.count == 3)
    clock.advance(1)
    let manualAllowed = await provider.refresh(force: true)
    assert(manualAllowed.lastError == .commandFailed && mock.pids.count == 4)

    // Verify 15 -> 30 -> 60 -> 120m exponential backoff for consecutive automatic transient failures.
    // Note: manualAllowed pushed floor to now + 15m without escalating the automatic tier (still tier 1).
    try mock.write("mixed_eof_auth", to: "mode")
    clock.advance(15 * 60 - 1)
    _ = await provider.refresh()
    assert(mock.pids.count == 4)
    clock.advance(1)
    let fail2 = await provider.refresh() // Auto failure #2 -> 30m
    assert(fail2.lastError == .commandFailed && mock.pids.count == 5)
    assert(fail2.retryAt == clock.now().addingTimeInterval(30 * 60))

    try mock.write("mixed_timeout_auth", to: "mode")
    clock.advance(30 * 60 - 1)
    _ = await provider.refresh()
    assert(mock.pids.count == 5)
    clock.advance(1)
    let fail3 = await provider.refresh() // Auto failure #3 -> 60m
    assert(fail3.lastError == .commandFailed && mock.pids.count == 6)
    assert(fail3.retryAt == clock.now().addingTimeInterval(60 * 60))

    clock.advance(60 * 60 - 1)
    _ = await provider.refresh()
    assert(mock.pids.count == 6)
    clock.advance(1)
    let fail4 = await provider.refresh() // Auto failure #4 -> 120m
    assert(fail4.lastError == .commandFailed && mock.pids.count == 7)
    assert(fail4.retryAt == clock.now().addingTimeInterval(120 * 60))

    // Backoff caps at 120m and automatically resumes once the proxy recovers.
    clock.advance(120 * 60 - 1)
    _ = await provider.refresh()
    assert(mock.pids.count == 7)
    clock.advance(1)
    try mock.write("success", to: "mode")
    try mock.write(String(decoding: usage("[]"), as: UTF8.self), to: "response")
    let recovered = await provider.refresh()
    assert(recovered.status == .success && recovered.snapshot?.fetchedAt == clock.now())
    assert(recovered.snapshot?.groups.isEmpty == true && recovered.lastError == nil && !recovered.isStale)
    assert(mock.pids.count == 8)
    let nextDue = await provider.nextAutomaticPollDate()
    assert(nextDue == clock.now().addingTimeInterval(15 * 60))

    // Explicit sign-out pauses auto-refresh and recovers by comparing failed Keychain revision vs current revision,
    // even when two consecutive external logins are both unlinked (`isUnlinked == true`).
    revision.set("rev-unlinked-1")
    clock.advance(30)
    try mock.write("auth", to: "mode")
    let signedOut = await provider.refresh(force: true)
    assert(signedOut.status == .authenticationRequired && signedOut.isStale && signedOut.usableSnapshot == nil)
    assert(mock.pids.count == 9)

    // Still on rev-unlinked-1 -> auto-poll stays paused indefinitely.
    clock.advance(120 * 60)
    let pausedSameRev = await provider.refresh()
    assert(pausedSameRev.status == .authenticationRequired && mock.pids.count == 9)

    // Logging out / transient Keychain read failure (orig rev -> nil -> orig rev) must NOT reset the baseline!
    revision.set(nil)
    clock.advance(15 * 60)
    let pausedMissingRev = await provider.refresh()
    assert(pausedMissingRev.status == .authenticationRequired && mock.pids.count == 9)

    // Keychain becomes readable again with the SAME failed revision -> must stay paused!
    revision.set("rev-unlinked-1")
    clock.advance(15 * 60)
    let pausedAfterNilBlip = await provider.refresh()
    assert(pausedAfterNilBlip.status == .authenticationRequired && mock.pids.count == 9,
           "Transient Keychain nil followed by the same failed revision must not unpause auto-refresh")

    // Signing into another unlinked external account (still != verifiedLoginRevision) must recover automatically.
    revision.set("rev-unlinked-2")
    try mock.write("success", to: "mode")
    let signedBackIn = await provider.refresh()
    assert(signedBackIn.status == .success && mock.pids.count == 10)

    // Also test direct rev-unlinked-2 -> rev-unlinked-3 recovery without an intermediate nil revision.
    clock.advance(30)
    try mock.write("auth", to: "mode")
    let signedOutAgain = await provider.refresh(force: true)
    assert(signedOutAgain.status == .authenticationRequired && mock.pids.count == 11)
    clock.advance(15 * 60)
    _ = await provider.refresh()
    assert(mock.pids.count == 11)
    revision.set("rev-unlinked-3")
    try mock.write("success", to: "mode")
    let directRecovered = await provider.refresh()
    assert(directRecovered.status == .success && mock.pids.count == 12)

    // Enrolled revision -> nil -> same enrolled revision must also stay paused.
    revision.set("rev-enrolled")
    clock.advance(30)
    try mock.write("auth", to: "mode")
    let enrolledSignedOut = await provider.refresh(force: true)
    assert(enrolledSignedOut.status == .authenticationRequired && mock.pids.count == 13)
    revision.set(nil)
    clock.advance(15 * 60)
    _ = await provider.refresh()
    assert(mock.pids.count == 13)
    revision.set("rev-enrolled")
    clock.advance(15 * 60)
    _ = await provider.refresh()
    assert(mock.pids.count == 13, "Enrolled revision -> nil -> same enrolled revision must stay paused")

    // Verify nextAutomaticPollDate() tracks completion timestamp + exact backoff without drifting.
    let timingClock = TestClock()
    let slowProvider = GoogleAntigravityQuotaProvider(
        reader: {
            timingClock.advance(1) // Simulates a 1-second request duration
            return AntigravityQuotaRead(groups: [])
        },
        now: timingClock.now
    )
    let slowFirst = await slowProvider.refresh()
    assert(slowFirst.status == .success && slowFirst.snapshot?.fetchedAt == Date(timeIntervalSince1970: 1_001))
    let dueAfterSuccess = await slowProvider.nextAutomaticPollDate()
    assert(dueAfterSuccess == Date(timeIntervalSince1970: 1_901),
           "Next automatic poll must schedule from completion time (t+1+900), not a fixed 900s cadence")
    timingClock.advance(899) // t = 1900 (1s before due)
    let beforeExactDue = await slowProvider.shouldRefresh(force: false)
    assert(!beforeExactDue)
    timingClock.advance(1)   // t = 1901 (exact due date)
    let canRunAtExactDue = await slowProvider.shouldRefresh(force: false)
    assert(canRunAtExactDue)
}

private func checkLegacyCLIBlockingAndUpgradeRecovery() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    let clock = TestClock()
    let cacheURL = mock.directory.appendingPathComponent(".local/quota.json")
    // Seed a valid cached snapshot first.
    let seeded = try AntigravityUsageJSON.parse(Data(fixture.utf8))
    let cachedSnapshot = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: seeded,
        fetchedAt: clock.now()
    )
    try AntigravityQuotaCache(url: cacheURL).save(cachedSnapshot)

    // Downgrade mock CLI to 1.5.21 (< 1.5.22).
    try mock.write("1.5.21", to: "version")
    clock.advance(15 * 60)
    let provider = GoogleAntigravityQuotaProvider(
        executableURL: mock.executable,
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        now: clock.now
    )
    let unsupported = await provider.refresh()
    assert(unsupported.status == .cliUnavailable && unsupported.lastError == .unsupportedVersion)
    assert(unsupported.snapshot == cachedSnapshot && unsupported.usableSnapshot == cachedSnapshot,
           "Outdated CLI must keep displaying cached readings")
    assert(mock.pids.isEmpty && !mock.legacyPCalled, "Outdated CLI must never invoke usage or -p /usage")
    assert(mock.versionPids.count == 1)

    // Subsequent auto-polls stay paused without even spawning --version while the binary is unchanged.
    clock.advance(30 * 60)
    let stillPaused = await provider.refresh()
    assert(stillPaused.lastError == .unsupportedVersion && mock.versionPids.count == 1 && mock.pids.isEmpty)

    // Upgrading the CLI binary to 1.5.22 automatically resumes polling.
    try mock.replaceExecutableWithUpgradeScript(version: "1.5.22")
    let upgraded = await provider.refresh()
    assert(upgraded.status == .success && upgraded.lastError == nil && upgraded.snapshot?.fetchedAt == clock.now())
    assert(mock.versionPids.count == 2 && mock.pids.count == 1 && !mock.legacyPCalled)

    // Missing CLI pauses auto-poll until the executable is installed.
    let installPath = mock.directory.appendingPathComponent("delayed-agy")
    let missingProvider = GoogleAntigravityQuotaProvider(executableURL: installPath, now: clock.now)
    let missingState = await missingProvider.refresh()
    assert(missingState.status == .cliUnavailable && missingState.lastError == .executableUnavailable)
    assert(missingState.usableSnapshot == nil)
    clock.advance(15 * 60)
    let missingCanRefresh = await missingProvider.shouldRefresh(force: false)
    assert(!missingCanRefresh)

    try FileManager.default.copyItem(at: mock.executable, to: installPath)
    let installed = await missingProvider.refresh()
    assert(installed.status == .success && installed.lastError == nil)
}

private func checkDiskCacheDuringRefresh() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    let url = mock.directory.appendingPathComponent(".local/quota.json")
    let clock = TestClock()
    func restart() -> GoogleAntigravityQuotaProvider {
        GoogleAntigravityQuotaProvider(executableURL: mock.executable, cacheURL: url, timeout: .seconds(5), now: clock.now)
    }
    let first = await restart().refresh()
    let bytes = try Data(contentsOf: url)
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    assert(attributes[.posixPermissions] as? Int == 0o600)
    clock.advance(15 * 60)
    let restarted = restart()
    assert(restarted.initialState.snapshot == first.snapshot && restarted.initialState.isStale)
    try mock.write("hang", to: "mode")
    let pending = Task { await restarted.refresh() }
    _ = try await mock.waitForRead(after: 1)
    let loading = await restarted.state()
    assert(loading.status == .loading && loading.snapshot == first.snapshot)
    let failed = await pending.value
    let retained = try Data(contentsOf: url)
    assert(failed.lastError == .timedOut && failed.snapshot == first.snapshot && retained == bytes)
    clock.advance(15 * 60)
    try mock.write("success", to: "mode")
    try mock.write(fixture.replacingOccurrences(of: "0.625", with: "0.42"), to: "response")
    let updated = await restarted.refresh()
    assert(restart().initialState.snapshot == updated.snapshot && updated.snapshot != first.snapshot)
    try Data("broken".utf8).write(to: url)
    assert(restart().initialState.status == .idle)
}

private func checkProcessLifecycle() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    try mock.write("gate", to: "mode")
    let provider = GoogleAntigravityQuotaProvider(executableURL: mock.executable)
    let first = Task { await provider.refresh() }
    _ = try await mock.waitForRead()
    let loading = await provider.state()
    assert(loading.status == .loading)
    let second = Task { await provider.refresh(force: true) }
    try await Task.sleep(for: .milliseconds(25))
    first.cancel() // Cancelling one caller must not abort the shared refresh while another waiter remains.
    try await Task.sleep(for: .milliseconds(40))
    try mock.write("", to: "release")
    _ = await first.value
    let secondResult = await second.value
    assert(secondResult.status == .success && mock.pids.count == 1)

    let hanging = try MockCLI()
    defer { hanging.remove() }
    try hanging.write("hang", to: "mode")
    let timed = GoogleAntigravityQuotaProvider(executableURL: hanging.executable, timeout: .seconds(3))
    let timeout = await timed.refresh()
    assert(timeout.status == .failed && timeout.lastError == .timedOut && hanging.pids.count == 1)

    let cancellation = try MockCLI()
    defer { cancellation.remove() }
    try cancellation.write("hang", to: "mode")
    let cancellable = GoogleAntigravityQuotaProvider(executableURL: cancellation.executable)
    let pending = Task { await cancellable.refresh() }
    let pid = try await cancellation.waitForRead()
    await cancellable.cancelRefresh()
    let cancelled = await pending.value
    assert(cancelled.status == .idle && cancelled.lastError == nil)
    for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    assert(kill(pid, 0) == -1 && errno == ESRCH)

    let missing = GoogleAntigravityQuotaProvider(executableURL: mock.directory.appendingPathComponent("missing"))
    let unavailable = await missing.refresh()
    assert(unavailable.status == .cliUnavailable && unavailable.lastError == .executableUnavailable)
    try mock.write("1.5.21", to: "version")
    let old = GoogleAntigravityQuotaProvider(executableURL: mock.executable)
    let unsupported = await old.refresh()
    assert(unsupported.status == .cliUnavailable && unsupported.lastError == .unsupportedVersion)
    assert(mock.pids.count == 1 && !mock.legacyPCalled, "Unsupported CLI must never receive usage or -p /usage")
}

private func checkContextSwapGenerationIsolation() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    try mock.write("gate", to: "mode")
    let cacheURL = mock.directory.appendingPathComponent("current.json")
    let provider = GoogleAntigravityQuotaProvider(
        executableURL: mock.executable,
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: "profile-a"
    )
    let inFlight = Task { await provider.refresh(force: true) }
    _ = try await mock.waitForRead()

    let swapped = await provider.replaceActiveContext(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: "profile-b",
        cachedSnapshot: nil,
        requestGuard: nil
    )
    assert(swapped.status == .idle && swapped.snapshot == nil && swapped.lastError == nil)

    try mock.write("", to: "release")
    _ = await inFlight.value
    try await Task.sleep(for: .milliseconds(50))

    let afterSwap = await provider.state()
    assert(afterSwap.status == .idle && afterSwap.snapshot == nil && afterSwap.lastError == nil,
           "Cancelled in-flight refresh from profile-a must not clobber profile-b")
    assert(!FileManager.default.fileExists(atPath: cacheURL.path))

    try mock.write("success", to: "mode")
    let freshB = await provider.refresh(force: true)
    assert(freshB.status == .success && freshB.snapshot?.profileID == "profile-b")
}

private func checkQuotaOwnershipSurvivesLoginRenewal() async throws {
    final class Revision: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "original"
        func read() -> String { lock.withLock { value } }
        func set(_ next: String) { lock.withLock { value = next } }
    }
    func authLog(_ address: String) -> String {
        "I1209 01:20:06.254742 1 server_oauth.go:251] applyAuthResult: email=\(address), authMethod=consumer, quotaProject=\n"
    }
    let alice = authLog("first@example.invalid")
    let bob = authLog("second@example.invalid")
    let digest = AntigravityQuotaCLI.identityHash(forEmail: "first@example.invalid")
    assert(digest.count == 64)
    assert(AntigravityQuotaCLI.accountEmail(in: Data((alice + authLog("FIRST@example.invalid")).utf8)) == "first@example.invalid")
    assert(AntigravityQuotaCLI.accountEmail(in: Data((alice + bob).utf8)) == nil)
    assert(AntigravityQuotaCLI.accountEmail(in: Data(alice.replacingOccurrences(of: "consumer", with: "enterprise").utf8)) == nil)

    let revision = Revision()
    let mock = try MockCLI()
    defer { mock.remove() }
    let tierPrefix = "I1209 01:20:07.000000 1 auth_provider.go:100] [AuthProvider] SetUserTier called with "
    let ultra = tierPrefix + #"userTier: "g1-ultra-tier", tierDisplayName: "Google AI Ultra""# + "\n"
    let free = tierPrefix + #"userTier: "free-tier", tierDisplayName: """# + "\n"
    let other = tierPrefix + #"userTier: "example-tier", tierDisplayName: "Education Plus""# + "\n"
    assert(AntigravityQuotaCLI.reportedTier(in: Data((ultra + free).utf8)) == "Free")
    assert(AntigravityQuotaCLI.reportedTier(in: Data(other.utf8)) == "Education Plus")
    assert(AntigravityQuotaCLI.reportedTier(in: Data(alice.utf8)) == nil)
    try mock.write(alice + ultra, to: "cli_log")
    let cacheURL = mock.directory.appendingPathComponent("current.json")
    let profileCacheURL = mock.directory.appendingPathComponent(antigravityHexFilename(for: "A"))
    let clock = TestClock()
    let provider = GoogleAntigravityQuotaProvider(
        executableURL: mock.executable, cacheURL: cacheURL, accountID: "current", profileID: "A",
        profileCacheDirectory: mock.directory, loginRevision: { revision.read() }, verifiedLoginRevision: "original",
        trackCLIIdentity: true, now: clock.now
    )
    let first = await provider.refresh(force: true)
    assert(first.snapshot?.profileID == "A" && first.snapshot?.cliIdentity == digest)
    assert(first.snapshot?.accountEmail == "first@example.invalid")
    assert(first.snapshot?.subscriptionTier == "Google AI Ultra")
    let logPath = try String(contentsOf: mock.directory.appendingPathComponent("log_path"), encoding: .utf8)
    assert(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: logPath).deletingLastPathComponent().path))

    // agy renews its token while the request is in flight. The same process still attests to A.
    clock.advance(30)
    try mock.write("gate", to: "mode")
    let task = Task { await provider.refresh(force: true) }
    _ = try await mock.waitForRead(after: 1)
    revision.set("renewed")
    try mock.write("", to: "release")
    let renewed = await task.value
    assert(renewed.snapshot?.profileID == "A" && renewed.snapshot?.cliIdentity == digest)
    assert(renewed.snapshot?.accountEmail == "first@example.invalid")
    assert(renewed.snapshot?.loginRevision == "")
    assert(AntigravityQuotaCache(url: profileCacheURL).load() == renewed.snapshot)

    // After restart the renewal is still recognized, even with the older registry revision.
    clock.advance(30)
    let restarted = GoogleAntigravityQuotaProvider(
        executableURL: mock.executable, cacheURL: cacheURL, accountID: "current", profileID: "A",
        savedQuota: renewed.snapshot, profileCacheDirectory: mock.directory, loginRevision: { revision.read() },
        verifiedLoginRevision: "original", trackCLIIdentity: true, now: clock.now
    )
    let next = await restarted.refresh(force: true)
    assert(next.snapshot?.profileID == "A" && next.snapshot?.loginRevision == "renewed")
    assert(restarted.initialState.snapshot?.accountEmail == "first@example.invalid")

    clock.advance(30)
    try mock.write("", to: "cli_log")
    let noEmail = await restarted.refresh(force: true)
    assert(noEmail.snapshot?.accountEmail == "first@example.invalid")
    assert(AntigravityQuotaCache(url: profileCacheURL).load() == noEmail.snapshot)

    clock.advance(30)
    try mock.write(bob, to: "cli_log")
    let different = await restarted.refresh(force: true)
    assert(different.snapshot?.isUnlinked == true && different.snapshot?.cliIdentity != digest)
    assert(different.snapshot?.accountEmail == "second@example.invalid")
    assert(AntigravityQuotaCache(url: profileCacheURL).load() == noEmail.snapshot)

    // A wake cache may share the last verified Keychain revision with a different CLI identity.
    let reopened = GoogleAntigravityQuotaProvider(
        cacheURL: cacheURL, accountID: "current", profileID: "A", savedQuota: noEmail.snapshot,
        loginRevision: { revision.read() }, verifiedLoginRevision: "renewed"
    )
    assert(reopened.initialState.snapshot?.isUnlinked == true)
    assert(reopened.initialState.snapshot?.accountEmail == "second@example.invalid")

    clock.advance(30)
    revision.set("external-account")
    try mock.write(alice + bob, to: "cli_log")
    let ambiguous = await restarted.refresh(force: true)
    assert(ambiguous.snapshot?.isUnlinked == true && ambiguous.snapshot?.accountEmail == nil)

    revision.set("switched-b")
    let groups = try AntigravityUsageJSON.parse(Data(fixture.utf8))
    let oldProfile = GoogleAntigravityQuotaProvider(
        accountID: "current", profileID: "B", loginRevision: { revision.read() },
        verifiedLoginRevision: "switched-b", trackCLIIdentity: true, reader: {
            revision.set("external-a")
            return AntigravityQuotaRead(groups: groups, cliIdentity: digest)
        }
    )
    let unverified = await oldProfile.establishSwitchedProfileQuota { _ in false }
    assert(unverified.snapshot?.isUnlinked == true, "An external account change must not be attributed to the switch target")
}

private func checkCancelledTaskCannotOverwriteNewerRefresh() async throws {
    actor Coordinator {
        enum Outcome {
            case succeed([AntigravityQuotaGroup])
            case fail(AntigravityQuotaError)
        }
        private var callIndex = 0
        private var startedSignals: [Int: CheckedContinuation<Void, Never>] = [:]
        private var startedCalls: Set<Int> = []
        private var releaseGates: [Int: CheckedContinuation<Outcome, Never>] = [:]
        private var queuedOutcomes: [Int: Outcome] = [:]

        func beginCall() async throws -> [AntigravityQuotaGroup] {
            callIndex += 1
            let index = callIndex
            startedCalls.insert(index)
            startedSignals.removeValue(forKey: index)?.resume()
            let outcome: Outcome
            if let queued = queuedOutcomes.removeValue(forKey: index) {
                outcome = queued
            } else {
                outcome = await withCheckedContinuation { continuation in
                    releaseGates[index] = continuation
                }
            }
            switch outcome {
            case .succeed(let groups): return groups
            case .fail(let error): throw error
            }
        }

        func waitStarted(_ index: Int) async {
            if startedCalls.contains(index) { return }
            await withCheckedContinuation { continuation in
                startedSignals[index] = continuation
            }
        }

        func release(_ index: Int, with outcome: Outcome) {
            if let gate = releaseGates.removeValue(forKey: index) {
                gate.resume(returning: outcome)
            } else {
                queuedOutcomes[index] = outcome
            }
        }
    }

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let cacheURL = temp.appendingPathComponent("current.json")
    let clock = TestClock()
    let coordinator = Coordinator()

    let freshGroups = try AntigravityUsageJSON.parse(usage(#"[{"name":"Gemini","buckets":[{"id":"short","window":"5h","remaining_fraction":0.88}]}]"#))
    let staleGroups = try AntigravityUsageJSON.parse(usage(#"[{"name":"Gemini","buckets":[{"id":"short","window":"5h","remaining_fraction":0.12}]}]"#))
    let newerGroups = try AntigravityUsageJSON.parse(usage(#"[{"name":"Gemini","buckets":[{"id":"short","window":"5h","remaining_fraction":0.91}]}]"#))

    let provider = GoogleAntigravityQuotaProvider(
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        reader: { AntigravityQuotaRead(groups: try await coordinator.beginCall()) },
        now: { clock.now() }
    )

    // 1. Old task is cancelled via waiter cancellation; a new task succeeds; old task then throws .commandFailed late.
    let task1 = Task { await provider.refresh() }
    await coordinator.waitStarted(1)
    task1.cancel()
    for _ in 0..<50 {
        let current = await provider.state()
        if current.status != .loading { break }
        try await Task.sleep(for: .milliseconds(10))
    }

    clock.advance(10)
    await coordinator.release(2, with: .succeed(freshGroups))
    let fresh = await provider.refresh(force: true)
    assert(fresh.status == .success && !fresh.isStale && fresh.lastError == nil && fresh.retryAt == nil)
    assert(fresh.snapshot?.groups == freshGroups)
    let expectedNextAfterFresh = await provider.nextAutomaticPollDate()
    assert(expectedNextAfterFresh == clock.now().addingTimeInterval(GoogleAntigravityQuotaProvider.defaultAutoRefreshInterval))

    // Late .commandFailed from cancelled task #1 must NOT mark fresh snapshot stale or set error/backoff.
    await coordinator.release(1, with: .fail(.commandFailed))
    _ = await task1.value
    try await Task.sleep(for: .milliseconds(30))
    let afterLateError = await provider.state()
    assert(afterLateError.status == .success && !afterLateError.isStale && afterLateError.lastError == nil && afterLateError.retryAt == nil,
           "Late .commandFailed from cancelled old task must not overwrite newer successful state")
    assert(afterLateError.snapshot == fresh.snapshot)
    let pollAfterLateError = await provider.nextAutomaticPollDate()
    assert(pollAfterLateError == expectedNextAfterFresh)

    // 2. Old task cancelled via cancelRefresh(); new task succeeds; old task then returns stale data late.
    clock.advance(35)
    let task3 = Task { await provider.refresh(force: true) }
    await coordinator.waitStarted(3)
    await provider.cancelRefresh()

    clock.advance(35)
    await coordinator.release(4, with: .succeed(newerGroups))
    let newer = await provider.refresh(force: true)
    assert(newer.status == .success && newer.snapshot?.groups == newerGroups && newer.lastError == nil)
    let expectedNextAfterNewer = await provider.nextAutomaticPollDate()

    await coordinator.release(3, with: .succeed(staleGroups))
    _ = await task3.value
    try await Task.sleep(for: .milliseconds(30))
    let afterLateSuccess = await provider.state()
    assert(afterLateSuccess.status == .success && afterLateSuccess.snapshot == newer.snapshot && afterLateSuccess.lastError == nil,
           "Late success from cancelled old task must not overwrite newer snapshot")
    assert(AntigravityQuotaCache(url: cacheURL).load() == newer.snapshot,
           "Late success from cancelled old task must not overwrite disk cache")
    let nextAfterLateSuccess = await provider.nextAutomaticPollDate()
    assert(nextAfterLateSuccess == expectedNextAfterNewer)

    // 3. Cancelled task throwing .commandFailed with NO subsequent task still must not write error or 15m backoff.
    clock.advance(35)
    let task5 = Task { await provider.refresh(force: true) }
    await coordinator.waitStarted(5)
    await provider.cancelRefresh()
    await coordinator.release(5, with: .fail(.commandFailed))
    _ = await task5.value
    try await Task.sleep(for: .milliseconds(30))
    let afterSoloCancel = await provider.state()
    assert(afterSoloCancel.lastError == nil && afterSoloCancel.snapshot == newer.snapshot,
           "Cancelled task throwing .commandFailed must not record a failure or escalate backoff")
    let nextAfterSoloCancel = await provider.nextAutomaticPollDate()
    assert(nextAfterSoloCancel == expectedNextAfterNewer)
}

private func checkDisappearingCABundle() throws {
    let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data().write(to: bundle)
    let keys = ["SSL_CERT_FILE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "NODE_EXTRA_CA_CERTS", "GIT_SSL_CAINFO"]
    let inherited = Dictionary(uniqueKeysWithValues: keys.map { ($0, bundle.path) })
    let present = AntigravityQuotaCLI.defaultEnvironment(inheriting: inherited)
    assert(keys.allSatisfy { present[$0] == bundle.path })
    try FileManager.default.removeItem(at: bundle)
    let missing = AntigravityQuotaCLI.defaultEnvironment(inheriting: inherited)
    assert(keys.allSatisfy { missing[$0] == nil })
}

@main struct AntigravityQuotaChecks {
    static func main() async throws {
        try checkDisappearingCABundle()
        try checkParser()
        print("Antigravity parser checks passed")
        try await checkErrorClassificationSamples()
        print("Antigravity mixed 503/EOF/timeout vs auth classification checks passed")
        try await checkCacheAndAuthentication()
        print("Antigravity cache, backoff, proxy recovery, and Keychain revision recovery checks passed")
        try await checkLegacyCLIBlockingAndUpgradeRecovery()
        print("Antigravity legacy CLI blocking (zero -p calls) and install/upgrade recovery checks passed")
        try await checkDiskCacheDuringRefresh()
        print("Antigravity restart, private cache replacement, and timeout retention checks passed")
        try await checkProcessLifecycle()
        try await checkContextSwapGenerationIsolation()
        try await checkQuotaOwnershipSurvivesLoginRenewal()
        try await checkCancelledTaskCannotOverwriteNewerRefresh()
        print("Antigravity process, timeout, cancellation, task-ID/generation isolation, and CLI discovery checks passed")
        try await checkRestrictionGuard()
        print("Antigravity restriction checks passed: classified 403, persistent block, account isolation, recovery, and lock")
        try await checkRateLimitCooldown()
        try await checkManualRefreshCooldown()
        print("Antigravity 429 and manual refresh cooldown checks passed")
    }
}
