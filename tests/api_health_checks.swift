import Foundation

@main struct APIHealthChecks {
    static func main() throws {
        try checkEmeraldHistory()
        var now = Date(timeIntervalSince1970: 1000)
        var changed = now
        var reads: [([String: APIResponseObservation]?) -> Void] = []
        var inode: UInt64 = 1
        let monitor = APIHealthMonitor(now: { now }, logVersion: {
            [APIHealthMonitor.FileVersion(inode: inode, size: 4096, modified: changed)]
        })
        monitor.start { reads.append($0) }
        defer { monitor.stop() }
        assert(reads.isEmpty)
        monitor.updateConnections(["emerald"])
        assert(reads.count == 1)
        assert(monitor.snapshot(for: "emerald").phase == .unverified)
        assert(!monitor.snapshot(for: "emerald").canCheck)

        func event(_ outcome: APIResponseObservation.Event.Outcome, status: Int?, at: TimeInterval = 1000) -> APIResponseObservation.Event {
            APIResponseObservation.Event(observedAt: at, expiresAt: at + 600, httpStatus: status, outcome: outcome)
        }

        let failure = event(.gatewayTimeout, status: 504)
        reads[0](["emerald": APIResponseObservation(latest: failure, lastFailure: failure, activity: nil)])
        assert(monitor.snapshot(for: "emerald").phase == .failed)
        assert(monitor.snapshot(for: "emerald").checkedAt == now)
        monitor.poll()
        assert(reads.count == 1) // Unchanged files do not trigger new scans.

        now += 2
        changed = now
        monitor.poll()
        let retry = event(.retrying, status: 504, at: 1001)
        reads[1](["emerald": APIResponseObservation(latest: failure, lastFailure: failure, activity: retry)])
        assert(monitor.snapshot(for: "emerald").phase == .detecting)
        assert(monitor.snapshot(for: "emerald").observation?.lastFailure?.httpStatus == 504)

        monitor.poll(force: true)
        let response = event(.responded, status: 200, at: 1002)
        reads[2](["emerald": APIResponseObservation(latest: response, lastFailure: failure, activity: nil)])
        assert(monitor.snapshot(for: "emerald").phase == .failed)
        assert(response.resultLabel == "结果未确认")
        assert(event(.access, status: 401, at: 1002).resultLabel == "API 认证被拒绝")
        assert(event(.access, status: 403, at: 1002).resultLabel == "API 访问被拒绝")
        assert(event(.access, status: 407, at: 1002).resultLabel == "代理需要认证")

        monitor.poll(force: true)
        reads[3](["emerald": APIResponseObservation(latest: response, lastFailure: nil, activity: nil)])
        assert(monitor.snapshot(for: "emerald").phase == .unverified)

        now += 2
        changed = now
        monitor.poll()
        let completed = event(.completed, status: 200, at: 1003)
        reads[4](["emerald": APIResponseObservation(latest: completed, lastFailure: nil, activity: nil)])
        assert(monitor.snapshot(for: "emerald").phase == .verified)
        inode += 1  // Replacement at the same size and modification time.
        monitor.poll()
        assert(reads.count == 6)
        let headers = event(.responded, status: 200, at: 1004)
        reads[5](["emerald": APIResponseObservation(latest: headers, lastFailure: nil, activity: nil, lastResult: completed)])
        assert(monitor.snapshot(for: "emerald").phase == .verified)
        inode += 1
        monitor.poll()
        let newerFailure = event(.connection, status: nil, at: 1004)
        reads[6](["emerald": APIResponseObservation(latest: newerFailure, lastFailure: newerFailure, activity: nil)])
        assert(monitor.snapshot(for: "emerald").phase == .failed)
        now += 600
        monitor.poll()
        assert(reads.count == 7 && monitor.snapshot(for: "emerald").phase == .unverified)
        assert(monitor.snapshot(for: "emerald").observation?.latest.resultLabel == "请求失败")

        monitor.poll(force: true)
        monitor.updateConnections(["other"])
        assert(monitor.snapshot(for: "emerald").observation == nil)
        reads[7](["emerald": APIResponseObservation(latest: failure, lastFailure: failure, activity: nil)])
        monitor.poll()
        assert(reads.count == 9)
        reads[8]([:])
        assert(monitor.snapshot(for: "other").canCheck && monitor.snapshot(for: "emerald").observation == nil)
        print("API health checks passed: read-only poll, status transitions, expiry, and route changes.")

        let suite = "LimitArcEmeraldTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        var probes: [(String, (EmeraldHealthMonitor.Result) -> Void)] = []
        let emerald = EmeraldHealthMonitor(preferences: preferences, now: { now })
        defer { emerald.stop() }
        let target = EmeraldHealthMonitor.Target(name: "emerald", revision: "key-1")
        emerald.start { probes.append(($0, $1)) }
        emerald.updateTarget(target)
        assert(!emerald.enabled && probes.isEmpty && emerald.snapshot().canCheck)
        emerald.setEnabled(true)
        assert(probes.count == 1 && probes[0].0 == "emerald")
        emerald.checkNow()
        emerald.updateTarget(target)
        assert(probes.count == 1 && emerald.snapshot().phase == .detecting)
        probes[0].1(.init(outcome: .completed, httpStatus: 200))
        assert(emerald.snapshot().phase == .verified && !emerald.snapshot().canCheck)
        now += 299
        emerald.poll()
        assert(probes.count == 1 && emerald.snapshot().canCheck)
        now += 1
        emerald.poll()
        assert(probes.count == 2)
        probes[1].1(.init(outcome: .timeout, httpStatus: nil))
        assert(emerald.snapshot().phase == .failed)
        now += 300
        emerald.poll()
        assert(probes.count == 3)
        probes[2].1(.init(outcome: .completed, httpStatus: 200))
        assert(emerald.snapshot().phase == .verified)
        emerald.setEnabled(false)
        now += 600
        emerald.poll()
        assert(probes.count == 3 && emerald.snapshot().phase == .verified)
        emerald.checkNow()
        assert(probes.count == 4)
        emerald.setEnabled(true)
        assert(probes.count == 4 && emerald.snapshot().phase == .detecting)
        probes[3].1(.init(outcome: .completed, httpStatus: 200))
        emerald.setEnabled(false)
        let restarted = EmeraldHealthMonitor(preferences: preferences, now: { now })
        defer { restarted.stop() }
        restarted.start { probes.append(($0, $1)) }
        restarted.updateTarget(target)
        restarted.checkNow()
        assert(!restarted.enabled && probes.count == 4 && !restarted.snapshot().canCheck)
        assert(restarted.snapshot().phase == .verified)
        print("Emerald scheduling checks passed: five-minute cadence, single flight, cooldown, recovery, settings, and restart.")
    }
}
