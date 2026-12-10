import Foundation
import UserNotifications

struct NotificationPreferences: Equatable {
    static let enabledKey = "notificationsEnabled"
    static let lowQuotaKey = "notificationsLowQuota"
    static let resetRecoveryKey = "notificationsResetRecovery"
    static let wakeFailuresKey = "notificationsWakeFailures"
    static let emeraldOutageKey = "notificationsEmeraldOutage"

    var enabled: Bool = true
    var lowQuota: Bool = true
    var resetRecovery: Bool = true
    var wakeFailures: Bool = true
    var emeraldOutage: Bool = true

    init(enabled: Bool = true, lowQuota: Bool = true, resetRecovery: Bool = true,
         wakeFailures: Bool = true, emeraldOutage: Bool = true) {
        self.enabled = enabled
        self.lowQuota = lowQuota
        self.resetRecovery = resetRecovery
        self.wakeFailures = wakeFailures
        self.emeraldOutage = emeraldOutage
    }

    init(preferences: UserDefaults) {
        enabled = preferences.object(forKey: Self.enabledKey) as? Bool ?? true
        lowQuota = preferences.object(forKey: Self.lowQuotaKey) as? Bool ?? true
        resetRecovery = preferences.object(forKey: Self.resetRecoveryKey) as? Bool ?? true
        wakeFailures = preferences.object(forKey: Self.wakeFailuresKey) as? Bool ?? true
        emeraldOutage = preferences.object(forKey: Self.emeraldOutageKey) as? Bool ?? true
    }

    func save(to preferences: UserDefaults) {
        preferences.set(enabled, forKey: Self.enabledKey)
        preferences.set(lowQuota, forKey: Self.lowQuotaKey)
        preferences.set(resetRecovery, forKey: Self.resetRecoveryKey)
        preferences.set(wakeFailures, forKey: Self.wakeFailuresKey)
        preferences.set(emeraldOutage, forKey: Self.emeraldOutageKey)
    }
}

enum LimitArcAlertKind: String, Equatable {
    case lowQuotaWarning
    case lowQuotaCritical
    case quotaRecovered
    case wakeFailed
    case emeraldDisconnected
    case emeraldRecovered
}

struct LimitArcNotification: Equatable {
    let id: String
    let kind: LimitArcAlertKind
    let title: String
    let body: String
}

struct QuotaAlertInput: Equatable {
    let service: String
    let accountKey: String
    let accountLabel: String
    let windowKey: String
    let windowLabel: String
    let percent: Double
    let resetsAt: TimeInterval?
    let estimated: Bool
}

struct WakePeriodAlertInput: Equatable {
    let service: String
    let periodTime: String
    let state: String
    let text: String
}

struct NotificationEvaluator: Equatable {
    static let warningThreshold: Double = 20
    static let criticalThreshold: Double = 5
    static let recoveryThreshold: Double = 95
    static let wakeGraceSeconds: TimeInterval = 30

    private static let failureStates: Set<String> = [
        "failed", "auth_failed", "quota_failed", "network_failed", "unknown"
    ]

    private struct QuotaMemory: Equatable {
        var lastPercent: Double
        var wasLow: Bool
        var warningCycle: String?
        var criticalCycle: String?
        var recoveryCycle: String?
    }

    private var quotaMemory: [String: QuotaMemory] = [:]
    private var wakeMemory: [String: String] = [:]
    private var wakeInitialized = false
    private var emeraldOutage: Bool?
    private var suppressUntil: TimeInterval = 0

    mutating func didWake(at now: TimeInterval) {
        suppressUntil = max(suppressUntil, now + Self.wakeGraceSeconds)
    }

    mutating func evaluateQuotas(_ items: [QuotaAlertInput],
                                 prefs: NotificationPreferences,
                                 now: TimeInterval) -> [LimitArcNotification] {
        var emitted: [LimitArcNotification] = []
        let suppressed = now < suppressUntil

        for item in items {
            guard !item.estimated, item.percent.isFinite else { continue }
            let key = "\(item.service)|\(item.accountKey)|\(item.windowKey)"
            let cycle = item.resetsAt.map { String(Int($0 / 60)) } ?? "none"

            guard var memory = quotaMemory[key] else {
                // First observation establishes baseline silently so startup never spams.
                let isLow = item.percent <= Self.warningThreshold
                let isCritical = item.percent <= Self.criticalThreshold
                quotaMemory[key] = QuotaMemory(
                    lastPercent: item.percent,
                    wasLow: isLow,
                    warningCycle: isLow ? cycle : nil,
                    criticalCycle: isCritical ? cycle : nil,
                    recoveryCycle: nil
                )
                continue
            }

            if item.percent <= Self.criticalThreshold {
                if !suppressed && prefs.enabled && prefs.lowQuota && memory.criticalCycle != cycle {
                    emitted.append(LimitArcNotification(
                        id: "quota-critical|\(key)|\(cycle)",
                        kind: .lowQuotaCritical,
                        title: "\(item.service) 额度告急",
                        body: "\(item.accountLabel) · \(item.windowLabel) 仅剩 \(Int(item.percent.rounded()))%"
                    ))
                    memory.criticalCycle = cycle
                    memory.warningCycle = cycle
                }
                memory.wasLow = true
            } else if item.percent <= Self.warningThreshold {
                if !suppressed && prefs.enabled && prefs.lowQuota && memory.warningCycle != cycle {
                    emitted.append(LimitArcNotification(
                        id: "quota-warning|\(key)|\(cycle)",
                        kind: .lowQuotaWarning,
                        title: "\(item.service) 额度偏低",
                        body: "\(item.accountLabel) · \(item.windowLabel) 剩余 \(Int(item.percent.rounded()))%"
                    ))
                    memory.warningCycle = cycle
                }
                memory.wasLow = true
            } else if item.percent >= Self.recoveryThreshold {
                if memory.wasLow {
                    if !suppressed && prefs.enabled && prefs.resetRecovery && memory.recoveryCycle != cycle {
                        emitted.append(LimitArcNotification(
                            id: "quota-recovered|\(key)|\(cycle)",
                            kind: .quotaRecovered,
                            title: "\(item.service) 额度已恢复",
                            body: "\(item.accountLabel) · \(item.windowLabel) 已重置至 \(Int(item.percent.rounded()))%"
                        ))
                        memory.recoveryCycle = cycle
                    }
                    memory.wasLow = false
                    memory.warningCycle = nil
                    memory.criticalCycle = nil
                }
            }

            memory.lastPercent = item.percent
            quotaMemory[key] = memory
        }

        return emitted
    }

    mutating func evaluateWakePeriods(_ items: [WakePeriodAlertInput],
                                      prefs: NotificationPreferences,
                                      now: TimeInterval) -> [LimitArcNotification] {
        guard !items.isEmpty else { return [] }
        if !wakeInitialized {
            for item in items {
                wakeMemory["\(item.service)|\(item.periodTime)"] = item.state
            }
            wakeInitialized = true
            return []
        }

        let suppressed = now < suppressUntil
        var emitted: [LimitArcNotification] = []
        for item in items {
            let key = "\(item.service)|\(item.periodTime)"
            let previous = wakeMemory[key]
            wakeMemory[key] = item.state
            let isFailure = Self.failureStates.contains(item.state)
            let wasFailure = previous.map { Self.failureStates.contains($0) } ?? false
            if isFailure && !wasFailure && !suppressed && prefs.enabled && prefs.wakeFailures {
                emitted.append(LimitArcNotification(
                    id: "wake-failed|\(key)|\(item.state)",
                    kind: .wakeFailed,
                    title: "\(item.service) 定时唤醒失败",
                    body: "\(item.periodTime) 时段状态：\(item.text)，可打开面板查看详情或重试。"
                ))
            }
        }
        return emitted
    }

    mutating func resetAPIOutageObservation() { emeraldOutage = nil }

    mutating func evaluateEmerald(isOutage: Bool,
                                  routeTitle: String,
                                  prefs: NotificationPreferences,
                                  now: TimeInterval) -> [LimitArcNotification] {
        guard let previous = emeraldOutage else {
            emeraldOutage = isOutage
            return []
        }
        emeraldOutage = isOutage
        guard previous != isOutage, now >= suppressUntil, prefs.enabled, prefs.emeraldOutage else {
            return []
        }
        if isOutage {
            return [LimitArcNotification(
                id: "emerald-outage|\(Int(now))",
                kind: .emeraldDisconnected,
                title: "\(routeTitle) 已确认断连",
                body: "连续两次探测失败，请检查网络连接或切换备用路由。"
            )]
        } else {
            return [LimitArcNotification(
                id: "emerald-recovered|\(Int(now))",
                kind: .emeraldRecovered,
                title: "\(routeTitle) 已恢复连通",
                body: "生成探测已通过，可继续正常使用。"
            )]
        }
    }
}

final class NotificationManager {
    private let preferences: UserDefaults
    private var evaluator = NotificationEvaluator()
    private(set) var settings: NotificationPreferences
    private var authorizationRequested = false
    private let deliverer: (LimitArcNotification) -> Void

    static var supportsSystemNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.object(forInfoDictionaryKey: "LimitArcUITesting") as? Bool != true
    }

    init(preferences: UserDefaults = .standard,
         deliverer: ((LimitArcNotification) -> Void)? = nil) {
        self.preferences = preferences
        self.settings = NotificationPreferences(preferences: preferences)
        if let deliverer {
            self.deliverer = deliverer
        } else if Self.supportsSystemNotifications {
            self.deliverer = { notification in
                let content = UNMutableNotificationContent()
                content.title = notification.title
                content.body = notification.body
                content.sound = .default
                let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)
                UNUserNotificationCenter.current().add(request)
            }
        } else {
            self.deliverer = { _ in }
        }
    }

    func requestAuthorizationIfNeeded() {
        guard Self.supportsSystemNotifications, settings.enabled, !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func update(_ transform: (inout NotificationPreferences) -> Void) {
        transform(&settings)
        settings.save(to: preferences)
        if settings.enabled { requestAuthorizationIfNeeded() }
    }

    func didWake(at now: Date = Date()) {
        evaluator.didWake(at: now.timeIntervalSince1970)
    }

    func observeQuotas(_ items: [QuotaAlertInput], now: Date = Date()) {
        let events = evaluator.evaluateQuotas(items, prefs: settings, now: now.timeIntervalSince1970)
        dispatch(events)
    }

    func observeWakePeriods(_ items: [WakePeriodAlertInput], now: Date = Date()) {
        let events = evaluator.evaluateWakePeriods(items, prefs: settings, now: now.timeIntervalSince1970)
        dispatch(events)
    }

    func observeEmerald(isOutage: Bool, routeTitle: String, now: Date = Date()) {
        let events = evaluator.evaluateEmerald(isOutage: isOutage, routeTitle: routeTitle,
                                               prefs: settings, now: now.timeIntervalSince1970)
        dispatch(events)
    }

    func resetAPIOutageObservation() { evaluator.resetAPIOutageObservation() }

    private func dispatch(_ events: [LimitArcNotification]) {
        guard !events.isEmpty else { return }
        requestAuthorizationIfNeeded()
        for event in events { deliverer(event) }
    }
}
