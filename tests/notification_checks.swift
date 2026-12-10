import Foundation

func runNotificationChecks() {
    var evaluator = NotificationEvaluator()
    let prefs = NotificationPreferences()
    let t0: TimeInterval = 1_760_000_000
    let reset1 = t0 + 5 * 3600
    let reset2 = reset1 + 5 * 3600

    func quota(_ pct: Double, reset: TimeInterval = reset1, estimated: Bool = false) -> QuotaAlertInput {
        QuotaAlertInput(service: "Codex", accountKey: "a1", accountLabel: "work",
                        windowKey: "5h", windowLabel: "5 小时", percent: pct,
                        resetsAt: reset, estimated: estimated)
    }

    // 1. Cold start baseline never emits even if already low
    assert(evaluator.evaluateQuotas([quota(15)], prefs: prefs, now: t0).isEmpty,
           "Startup baseline must stay silent")

    // 2. Drop to critical <= 5% emits once per reset cycle
    let crit1 = evaluator.evaluateQuotas([quota(4)], prefs: prefs, now: t0 + 60)
    assert(crit1.count == 1 && crit1[0].kind == .lowQuotaCritical)
    assert(evaluator.evaluateQuotas([quota(3)], prefs: prefs, now: t0 + 120).isEmpty,
           "Same cycle critical alert must deduplicate")

    // 3. Estimated reset is ignored
    assert(evaluator.evaluateQuotas([quota(100, reset: reset1, estimated: true)], prefs: prefs, now: reset1 + 10).isEmpty)

    // 4. Confirmed recovery >= 95% emits quotaRecovered and rearms thresholds
    let rec = evaluator.evaluateQuotas([quota(100, reset: reset2)], prefs: prefs, now: reset1 + 30)
    assert(rec.count == 1 && rec[0].kind == .quotaRecovered)

    // 5. Next cycle drop to 18% triggers warning again
    let warn = evaluator.evaluateQuotas([quota(18, reset: reset2)], prefs: prefs, now: reset1 + 1800)
    assert(warn.count == 1 && warn[0].kind == .lowQuotaWarning)
    assert(evaluator.evaluateQuotas([quota(16, reset: reset2)], prefs: prefs, now: reset1 + 1900).isEmpty)

    // 6. Wake grace suppresses alerts for 30s
    evaluator.didWake(at: reset1 + 2000)
    assert(evaluator.evaluateQuotas([quota(4, reset: reset2)], prefs: prefs, now: reset1 + 2010).isEmpty,
           "Sleep wake grace period must suppress alerts")

    // 7. Wake period failure transition (after wake grace period expires)
    let t2 = reset1 + 2100
    let w0 = [WakePeriodAlertInput(service: "Codex", periodTime: "06:00", state: "waiting", text: "待执行")]
    assert(evaluator.evaluateWakePeriods(w0, prefs: prefs, now: t2).isEmpty)
    let wFail = [WakePeriodAlertInput(service: "Codex", periodTime: "06:00", state: "auth_failed", text: "认证失败")]
    let failEvents = evaluator.evaluateWakePeriods(wFail, prefs: prefs, now: t2 + 60)
    assert(failEvents.count == 1 && failEvents[0].kind == .wakeFailed)
    assert(evaluator.evaluateWakePeriods(wFail, prefs: prefs, now: t2 + 120).isEmpty,
           "Repeated failure state must not spam")

    // 8. Emerald confirmed outage & recovery
    assert(evaluator.evaluateEmerald(isOutage: false, routeTitle: "Emerald API", prefs: prefs, now: t2).isEmpty)
    let down = evaluator.evaluateEmerald(isOutage: true, routeTitle: "Emerald API", prefs: prefs, now: t2 + 300)
    assert(down.count == 1 && down[0].kind == .emeraldDisconnected)
    assert(evaluator.evaluateEmerald(isOutage: true, routeTitle: "Emerald API", prefs: prefs, now: t2 + 600).isEmpty)
    let up = evaluator.evaluateEmerald(isOutage: false, routeTitle: "Emerald API", prefs: prefs, now: t2 + 900)
    assert(up.count == 1 && up[0].kind == .emeraldRecovered)

    // 9. Master switch off suppresses everything
    var mutedPrefs = prefs
    mutedPrefs.enabled = false
    assert(evaluator.evaluateEmerald(isOutage: true, routeTitle: "Emerald API", prefs: mutedPrefs, now: t2 + 1200).isEmpty)

    print("Notification checks passed: cold-start silence, low/critical dedupe, recovery rearm, wake grace, wake failure, and Emerald outage.")
}

@main enum NotificationCheckRunner {
    static func main() {
        runNotificationChecks()
    }
}
