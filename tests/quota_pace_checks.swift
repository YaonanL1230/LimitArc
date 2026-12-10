import Foundation

func runQuotaPaceChecks() {
    var tracker = QuotaPaceTracker()
    let t0: TimeInterval = 1_760_000_000
    let resetAt = t0 + 5 * 3600

    // 1. Single sample -> no forecast
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 80, observedAt: t0, resetsAt: resetAt)
    assert(tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                            currentPercent: 80, resetsAt: resetAt,
                            now: Date(timeIntervalSince1970: t0 + 60)) == nil,
           "Single sample must not produce a forecast")

    // 2. Span below 5 minutes -> no forecast
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 75, observedAt: t0 + 180, resetsAt: resetAt)
    assert(tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                            currentPercent: 75, resetsAt: resetAt,
                            now: Date(timeIntervalSince1970: t0 + 180)) == nil,
           "Span shorter than 5 minutes must not produce a forecast")

    // 3. Linear depletion: 20% in 30 minutes => 40%/h. Remaining 60% => 1.5h < 4.5h until reset => projectedDepletion
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 60, observedAt: t0 + 1800, resetsAt: resetAt)
    let fast = tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                                currentPercent: 60, resetsAt: resetAt,
                                now: Date(timeIntervalSince1970: t0 + 1800))
    assert(fast != nil, "Valid 30-minute burn must produce a forecast")
    assert(fast!.status == .projectedDepletion, "40%/h with 60% left and 4.5h to reset must warn of depletion")
    assert(abs(fast!.burnRatePerHour - 40.0) < 0.01)
    assert(abs(fast!.secondsUntilDepletion - 5400) < 5)
    assert(fast!.compactSummary().contains("1h 30m"))

    // 4. Estimated reset sample is ignored
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 100, observedAt: t0 + 2400, resetsAt: resetAt, estimated: true)
    let stillFast = tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                                     currentPercent: 60, resetsAt: resetAt,
                                     now: Date(timeIntervalSince1970: t0 + 2400))
    assert(stillFast?.status == .projectedDepletion, "Estimated samples must not reset baseline")

    // 5. Real reset (quota jumps back to 100 or reset timestamp advances) clears baseline
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 100, observedAt: resetAt + 60, resetsAt: resetAt + 5 * 3600)
    assert(tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                            currentPercent: 100, resetsAt: resetAt + 5 * 3600,
                            now: Date(timeIntervalSince1970: resetAt + 60)) == nil,
           "Real reset must clear previous window samples")

    // 6. Slow burn => safe (10% in 1h => 10%/h, remaining 90% => 9h > 4h remaining)
    let t1 = resetAt + 60
    let reset1 = resetAt + 5 * 3600
    tracker.record(service: "codex", accountID: "acct-1", window: "5h",
                   remainingPercent: 90, observedAt: t1 + 3600, resetsAt: reset1)
    let safe = tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                                currentPercent: 90, resetsAt: reset1,
                                now: Date(timeIntervalSince1970: t1 + 3600))
    assert(safe?.status == .safe, "Slow burn projected past reset must be safe")
    assert(safe?.compactSummary() == "预计可撑到重置")

    // 7. Zero percent remaining -> nil (already depleted)
    assert(tracker.forecast(service: "codex", accountID: "acct-1", window: "5h",
                            currentPercent: 0, resetsAt: reset1,
                            now: Date(timeIntervalSince1970: t1 + 3600)) == nil)

    // 8. Persistence round-trip
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("quota-pace-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }
    tracker.save(to: tmp)
    let reloaded = QuotaPaceTracker.load(from: tmp)
    assert(reloaded == tracker, "Saved pace tracker must round-trip cleanly")

    print("Quota pace checks passed: burn rate, depletion projection, reset clearing, estimated filtering, and persistence.")
}

@main enum QuotaPaceCheckRunner {
    static func main() {
        runQuotaPaceChecks()
    }
}
