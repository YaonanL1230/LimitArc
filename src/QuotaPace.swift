import Foundation

struct QuotaPaceSample: Codable, Equatable {
    let timestamp: TimeInterval
    let remainingPercent: Double
    let resetsAt: TimeInterval?
}

enum QuotaPaceStatus: String, Equatable {
    case safe
    case elevated
    case projectedDepletion
}

struct QuotaPaceForecast: Equatable {
    let burnRatePerHour: Double
    let secondsUntilDepletion: TimeInterval
    let resetsAt: TimeInterval?
    let status: QuotaPaceStatus

    static func compactDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let minutes = Int(clamped / 60)
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        if hours < 24 {
            return remMinutes == 0 ? "\(hours)h" : String(format: "%dh %02dm", hours, remMinutes)
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours == 0 ? "\(days)d" : "\(days)d \(remHours)h"
    }

    var rateText: String {
        burnRatePerHour >= 10
            ? String(format: "%.0f%%/小时", burnRatePerHour)
            : String(format: "%.1f%%/小时", burnRatePerHour)
    }

    func compactSummary(now: Date = Date()) -> String {
        switch status {
        case .projectedDepletion:
            return "按当前速率约 \(Self.compactDuration(secondsUntilDepletion)) 后耗尽"
        case .elevated:
            return "消耗偏快 · \(rateText)"
        case .safe:
            return "预计可撑到重置"
        }
    }

    func detailHelp(now: Date = Date()) -> String {
        let depletion = Self.compactDuration(secondsUntilDepletion)
        switch status {
        case .projectedDepletion:
            return "消耗速率：约 \(rateText)\n节奏预测：按当前速率约 \(depletion) 后耗尽（早于重置）"
        case .elevated:
            if let resetsAt, resetsAt > now.timeIntervalSince1970 {
                return "消耗速率：约 \(rateText)\n节奏预测：消耗偏快，预计 \(depletion) 后见底（接近重置）"
            }
            return "消耗速率：约 \(rateText)\n节奏预测：消耗偏快，预计 \(depletion) 后见底"
        case .safe:
            if let resetsAt, resetsAt > now.timeIntervalSince1970 {
                return "消耗速率：约 \(rateText)\n节奏预测：按当前速率可撑到重置"
            }
            return "消耗速率：约 \(rateText)\n节奏预测：预计可维持约 \(depletion)"
        }
    }
}

struct QuotaPaceTracker: Codable, Equatable {
    static let minSpanSeconds: TimeInterval = 300
    static let minDropPercent: Double = 2.0
    static let maxSamplesPerSeries = 60

    private(set) var series: [String: [QuotaPaceSample]] = [:]

    static func seriesKey(service: String, accountID: String, window: String) -> String {
        "\(service)|\(accountID)|\(window)"
    }

    @discardableResult
    mutating func record(service: String, accountID: String, window: String,
                         remainingPercent: Double, observedAt: TimeInterval,
                         resetsAt: TimeInterval?, estimated: Bool = false) -> Bool {
        guard !estimated,
              remainingPercent.isFinite, observedAt.isFinite,
              remainingPercent >= 0, remainingPercent <= 100 else { return false }
        let key = Self.seriesKey(service: service, accountID: accountID, window: window)
        var samples = series[key] ?? []
        if let last = samples.last {
            if observedAt <= last.timestamp { return false }
            let resetAdvanced: Bool = {
                guard let oldReset = last.resetsAt, let newReset = resetsAt else { return false }
                return newReset > oldReset + 60
            }()
            let quotaRefilled = remainingPercent > last.remainingPercent + 1.0
            if resetAdvanced || quotaRefilled {
                samples = []
            }
        }
        samples.append(QuotaPaceSample(timestamp: observedAt, remainingPercent: remainingPercent, resetsAt: resetsAt))
        let maxAge: TimeInterval = window.contains("5h") ? 6 * 3600 : 7 * 86_400
        let cutoff = observedAt - maxAge
        samples.removeAll { $0.timestamp < cutoff }
        if samples.count > Self.maxSamplesPerSeries {
            samples.removeFirst(samples.count - Self.maxSamplesPerSeries)
        }
        series[key] = samples
        return true
    }

    func forecast(service: String, accountID: String, window: String,
                  currentPercent: Double?, resetsAt: TimeInterval?,
                  now: Date = Date()) -> QuotaPaceForecast? {
        guard let current = currentPercent, current.isFinite, current > 0, current <= 100 else { return nil }
        let key = Self.seriesKey(service: service, accountID: accountID, window: window)
        guard let samples = series[key], samples.count >= 2,
              let earliest = samples.first, let latest = samples.last else { return nil }

        let nowEpoch = now.timeIntervalSince1970
        let maxStaleness: TimeInterval = window.contains("5h") ? 2 * 3600 : 24 * 3600
        guard nowEpoch - latest.timestamp <= maxStaleness else { return nil }
        if let reset = resetsAt, reset <= nowEpoch { return nil }

        let dt = latest.timestamp - earliest.timestamp
        let drop = earliest.remainingPercent - latest.remainingPercent
        guard dt >= Self.minSpanSeconds, drop >= Self.minDropPercent else { return nil }

        let burnRatePerHour = drop / (dt / 3600.0)
        guard burnRatePerHour.isFinite, burnRatePerHour > 0 else { return nil }

        let secondsToZero = (current / burnRatePerHour) * 3600.0
        guard secondsToZero.isFinite, secondsToZero > 0 else { return nil }

        let status: QuotaPaceStatus
        if let reset = resetsAt, reset > nowEpoch {
            let remainingUntilReset = reset - nowEpoch
            if secondsToZero < remainingUntilReset * 0.95 {
                status = .projectedDepletion
            } else if secondsToZero < remainingUntilReset * 1.25 {
                status = .elevated
            } else {
                status = .safe
            }
        } else {
            status = secondsToZero < 3600 ? .elevated : .safe
        }

        return QuotaPaceForecast(
            burnRatePerHour: burnRatePerHour,
            secondsUntilDepletion: secondsToZero,
            resetsAt: resetsAt,
            status: status
        )
    }

    static func load(from url: URL) -> QuotaPaceTracker {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(QuotaPaceTracker.self, from: data) else {
            return QuotaPaceTracker()
        }
        return decoded
    }

    func save(to url: URL) {
        guard let encoded = try? JSONEncoder().encode(self) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? encoded.write(to: url, options: .atomic)
    }
}
