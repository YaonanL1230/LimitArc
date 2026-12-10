import Foundation

func runSmartSwitchChecks() {
    let reset: TimeInterval = 1_760_018_000
    let aLow = SmartSwitchCandidate(id: "a", title: "Alpha", fiveHourPercent: 4, weeklyPercent: 50,
                                    hasError: false, updatedAt: 100, resetsAt: reset)
    let aHealthy = SmartSwitchCandidate(id: "a", title: "Alpha", fiveHourPercent: 25, weeklyPercent: 50,
                                        hasError: false, updatedAt: 100, resetsAt: reset)
    let bMid = SmartSwitchCandidate(id: "b", title: "Beta", fiveHourPercent: 60, weeklyPercent: 40,
                                    hasError: false, updatedAt: 100, resetsAt: reset)
    let cHigh = SmartSwitchCandidate(id: "c", title: "Gamma", fiveHourPercent: 85, weeklyPercent: 30,
                                     hasError: false, updatedAt: 90, resetsAt: reset)
    let dError = SmartSwitchCandidate(id: "d", title: "Delta", fiveHourPercent: 95, weeklyPercent: 95,
                                      hasError: true, updatedAt: 120, resetsAt: reset)
    let eZeroWeek = SmartSwitchCandidate(id: "e", title: "Epsilon", fiveHourPercent: 90, weeklyPercent: 0,
                                         hasError: false, updatedAt: 120, resetsAt: reset)

    // 1. Healthy current account -> no recommendation
    assert(SmartSwitchAdvisor.recommend(service: "codex", currentID: "a", candidates: [aHealthy, bMid, cHigh]) == nil)

    // 2. Low current account -> picks highest valid 5h alternative, skipping error & zero-weekly accounts
    let rec = SmartSwitchAdvisor.recommend(service: "codex", currentID: "a", candidates: [aLow, bMid, cHigh, dError, eZeroWeek])
    assert(rec != nil)
    assert(rec?.targetID == "c" && rec?.targetTitle == "Gamma" && rec?.targetFiveHourPercent == 85)

    // 3. Dismiss key suppresses recommendation for that reset window
    let dismissed = SmartSwitchAdvisor.recommend(service: "codex", currentID: "a",
                                                 candidates: [aLow, cHigh],
                                                 dismissedKeys: [rec!.dismissKey])
    assert(dismissed == nil)

    // 4. New reset window produces a fresh dismissKey and re-enables recommendation
    let aNextWindow = SmartSwitchCandidate(id: "a", title: "Alpha", fiveHourPercent: 2, weeklyPercent: 40,
                                           hasError: false, updatedAt: 200, resetsAt: reset + 18_000)
    let nextRec = SmartSwitchAdvisor.recommend(service: "codex", currentID: "a",
                                               candidates: [aNextWindow, cHigh],
                                               dismissedKeys: [rec!.dismissKey])
    assert(nextRec != nil && nextRec?.targetID == "c")

    // 5. No currentID (e.g. API route active) -> nil
    assert(SmartSwitchAdvisor.recommend(service: "codex", currentID: nil, candidates: [aLow, cHigh]) == nil)

    // 6. Alternative below minimum threshold (< 20%) -> nil
    let bLow = SmartSwitchCandidate(id: "b", title: "Beta", fiveHourPercent: 15, weeklyPercent: 50,
                                    hasError: false, updatedAt: 100, resetsAt: reset)
    assert(SmartSwitchAdvisor.recommend(service: "codex", currentID: "a", candidates: [aLow, bLow]) == nil)

    print("Smart switch checks passed: threshold gating, ranking, error/zero-weekly filtering, and per-window dismissal.")
}

@main enum SmartSwitchCheckRunner {
    static func main() {
        runSmartSwitchChecks()
    }
}
