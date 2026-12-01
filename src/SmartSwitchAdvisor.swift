import Foundation

struct SmartSwitchCandidate: Equatable {
    let id: String
    let title: String
    let fiveHourPercent: Double?
    let weeklyPercent: Double?
    let hasError: Bool
    let updatedAt: TimeInterval?
    let resetsAt: TimeInterval?
}

struct SmartSwitchRecommendation: Equatable {
    let service: String
    let currentID: String
    let targetID: String
    let targetTitle: String
    let targetFiveHourPercent: Double
    let dismissKey: String

    var summaryText: String {
        String(format: "当前 5h 额度告急 · 建议切至 %@ (%.0f%%)", targetTitle, targetFiveHourPercent)
    }
}

enum SmartSwitchAdvisor {
    static let lowThreshold: Double = 5.0
    static let minimumTargetPercent: Double = 20.0

    static func recommend(service: String,
                          currentID: String?,
                          candidates: [SmartSwitchCandidate],
                          dismissedKeys: Set<String> = []) -> SmartSwitchRecommendation? {
        guard let currentID,
              let current = candidates.first(where: { $0.id == currentID }),
              !current.hasError,
              let currentFive = current.fiveHourPercent,
              currentFive.isFinite,
              currentFive <= lowThreshold else {
            return nil
        }

        let resetBucket = current.resetsAt.map { String(Int($0 / 60)) } ?? "none"
        let dismissKey = "\(service)|\(current.id)|\(resetBucket)"
        guard !dismissedKeys.contains(dismissKey) else { return nil }

        let alternatives = candidates.filter { candidate in
            guard candidate.id != current.id,
                  !candidate.hasError,
                  let five = candidate.fiveHourPercent,
                  five.isFinite,
                  five >= minimumTargetPercent else {
                return false
            }
            if let weekly = candidate.weeklyPercent, weekly.isFinite, weekly <= 0 {
                return false
            }
            return true
        }

        guard let best = alternatives.max(by: { lhs, rhs in
            let l5 = lhs.fiveHourPercent ?? -1
            let r5 = rhs.fiveHourPercent ?? -1
            if l5 != r5 { return l5 < r5 }
            let lw = lhs.weeklyPercent ?? -1
            let rw = rhs.weeklyPercent ?? -1
            if lw != rw { return lw < rw }
            let lu = lhs.updatedAt ?? -1
            let ru = rhs.updatedAt ?? -1
            if lu != ru { return lu < ru }
            return lhs.id > rhs.id
        }), let bestFive = best.fiveHourPercent else {
            return nil
        }

        return SmartSwitchRecommendation(
            service: service,
            currentID: current.id,
            targetID: best.id,
            targetTitle: best.title,
            targetFiveHourPercent: bestFive,
            dismissKey: dismissKey
        )
    }
}
