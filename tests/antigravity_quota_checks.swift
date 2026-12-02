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
            print((root / 'version').read_text())
            sys.exit(0)
        expected = ['-p', '/usage', '--output-format', 'json', '--settings', '{"disableSlashCommands":false}']
        if sys.argv[1:] != expected or sys.stdin.read():
            sys.exit(99)
        mode = (root / 'mode').read_text()
        if mode == 'hang':
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        with (root / 'invocations').open('a') as log:
            print(os.getpid(), file=log)
        if mode == 'hang':
            time.sleep(30)
        if mode == 'gate':
            while not (root / 'release').exists():
                time.sleep(0.01)
        if mode == 'auth':
            print('Authentication required. Please sign in.', file=sys.stderr)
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
        try write("1.5.9", to: "version")
        try write(fixture, to: "response")
        try write("success", to: "mode")
    }

    func write(_ value: String, to name: String) throws {
        try value.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    var pids: [Int32] {
        let contents = try? String(contentsOf: directory.appendingPathComponent("invocations"), encoding: .utf8)
        return contents?.split(separator: "\n").compactMap { Int32($0) } ?? []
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
        GoogleAntigravityQuotaProvider(accountID: "A", reader: { try await restriction.perform { try await read() } },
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
    let recover: @Sendable () async throws -> AntigravityQuotaRead = {
        try await restriction.perform(recovery: true) { try await read() }
    }
    try mock.write("network", to: "mode")
    let failedRecovery = await restarted.refresh(recovery: true, reader: recover)
    assert(failedRecovery.lastError == .providerRestricted && mock.pids.count == 2)
    let stillBlocked = try restriction.isRestricted()
    assert(stillBlocked)
    try mock.write("success", to: "mode")
    let success = await restarted.refresh(recovery: true, reader: recover)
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

private func checkCacheAndAuthentication() async throws {
    let mock = try MockCLI()
    defer { mock.remove() }
    let clock = TestClock()
    let provider = GoogleAntigravityQuotaProvider(executableURL: mock.executable, now: clock.now)
    let idle = await provider.state()
    assert(idle.status == .idle)
    let fresh = await provider.refresh()
    assert(fresh.status == .success && fresh.snapshot?.fetchedAt == clock.now() && !fresh.isStale)
    assert(fresh.snapshot?.groups.count == 2 && mock.pids.count == 1)

    clock.advance(19)
    let cached = await provider.refresh()
    assert(cached == fresh && mock.pids.count == 1)
    clock.advance(1)
    let expired = await provider.state()
    assert(expired.status == .stale && expired.isStale)
    try mock.write("network", to: "mode")
    let offline = await provider.refresh()
    assert(offline.status == .stale && offline.lastError == .commandFailed && offline.snapshot == fresh.snapshot)
    let throttled = await provider.refresh(force: true)
    assert(throttled == offline && mock.pids.count == 2)

    clock.advance(30)
    try mock.write("success", to: "mode")
    try mock.write(String(decoding: usage("[]"), as: UTF8.self), to: "response")
    let recovered = await provider.refresh()
    assert(recovered.status == .success && recovered.snapshot?.fetchedAt == clock.now())
    assert(recovered.snapshot?.groups.isEmpty == true && recovered.lastError == nil && !recovered.isStale)

    clock.advance(5)
    try mock.write("auth", to: "mode")
    let signedOut = await provider.refresh(force: true)
    assert(signedOut.status == .authenticationRequired && signedOut.isStale && signedOut.snapshot == recovered.snapshot)
    clock.advance(29)
    let waiting = await provider.refresh()
    assert(waiting == signedOut && mock.pids.count == 4)
    clock.advance(1)
    try mock.write("success", to: "mode")
    let signedBackIn = await provider.refresh()
    assert(signedBackIn.status == .success && mock.pids.count == 5)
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
    clock.advance(21)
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
    clock.advance(30)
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
    try mock.write("1.0.0", to: "version")
    let old = GoogleAntigravityQuotaProvider(executableURL: mock.executable)
    let unsupported = await old.refresh()
    assert(unsupported.status == .cliUnavailable && unsupported.lastError == .unsupportedVersion)
    assert(mock.pids.count == 1, "Unsupported CLI must never receive /usage")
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

@main struct AntigravityQuotaChecks {
    static func main() async throws {
        try checkParser()
        print("Antigravity parser checks passed")
        try await checkCacheAndAuthentication()
        print("Antigravity cache, retry, and sign-in checks passed")
        try await checkDiskCacheDuringRefresh()
        print("Antigravity restart, private cache replacement, and timeout retention checks passed")
        try await checkProcessLifecycle()
        try await checkContextSwapGenerationIsolation()
        print("Antigravity process, timeout, cancellation, generation isolation, and CLI discovery checks passed")
        try await checkRestrictionGuard()
        print("Antigravity restriction checks passed: classified 403, persistent block, account isolation, recovery, and lock")
        try await checkRateLimitCooldown()
        try await checkManualRefreshCooldown()
        print("Antigravity 429 and manual refresh cooldown checks passed")
    }
}
