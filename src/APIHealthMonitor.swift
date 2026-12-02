import Foundation

struct APIResponseObservation: Decodable, Equatable {
    struct Event: Decodable, Equatable {
        enum Outcome: String, Decodable {
            case responded, completed, unverified, streaming, retrying, access, limited, incompatible
            case timeout, gatewayTimeout, upstreamError, dns, tls, connection, stream, requestError
            case configuration

            var isOutageFailure: Bool {
                switch self {
                case .timeout, .connection, .dns, .tls, .stream, .gatewayTimeout, .upstreamError:
                    return true
                default:
                    return false
                }
            }

            var isFailure: Bool {
                switch self {
                case .completed, .responded, .unverified, .streaming, .retrying:
                    return false
                default:
                    return true
                }
            }
        }

        let observedAt: TimeInterval
        let expiresAt: TimeInterval
        let httpStatus: Int?
        let outcome: Outcome

        func isFresh(at time: TimeInterval) -> Bool { observedAt <= time && time < expiresAt }

        var resultLabel: String {
            switch outcome {
            case .completed: return "生成完成"
            case .responded, .unverified: return "结果未确认"
            case .streaming: return "请求中"
            case .retrying: return "重试中"
            case .timeout: return httpStatus.map { "请求超时 (HTTP \($0))" } ?? "请求超时"
            case .gatewayTimeout: return httpStatus.map { "网关超时 (HTTP \($0))" } ?? "网关超时"
            case .upstreamError: return httpStatus.map { "上游异常 (HTTP \($0))" } ?? "上游异常"
            case .connection: return "连接失败"
            case .dns: return "DNS 解析失败"
            case .tls: return "TLS 握手失败"
            case .stream: return "流中断"
            case .limited: return httpStatus.map { "请求限流 (HTTP \($0))" } ?? "请求限流"
            case .incompatible: return httpStatus.map { "请求不兼容 (HTTP \($0))" } ?? "请求不兼容"
            case .access:
                switch httpStatus {
                case 401: return "API 认证被拒绝"
                case 407: return "代理需要认证"
                default: return "API 访问被拒绝"
                }
            case .configuration: return "配置不可用"
            case .requestError: return httpStatus.map { "请求失败 (HTTP \($0))" } ?? "请求失败"
            }
        }
    }

    let latest: Event
    let lastFailure: Event?
    let activity: Event?
    var lastResult: Event? = nil

    var confirmedResult: Event? {
        switch latest.outcome {
        case .responded, .unverified, .streaming, .retrying: return lastResult ?? lastFailure
        default: return latest
        }
    }
}

// Owns its request and clock independently of the currently selected account.
final class EmeraldHealthMonitor {
    struct Target: Equatable {
        let name: String
        let revision: String?
    }

    struct Result: Decodable {
        let outcome: APIResponseObservation.Event.Outcome
        let httpStatus: Int?
    }

    typealias Probe = (String, @escaping (Result) -> Void) -> Void

    static let interval: TimeInterval = 300
    static let wakeGrace: TimeInterval = 25
    static let confirmationDelay: TimeInterval = 8
    static let manualCooldown: TimeInterval = 60
    static let resultTTL: TimeInterval = 600
    static let enabledKey = "emeraldAutomaticHealthEnabled"
    private static let lastStartKey = "emeraldHealthLastStart"
    private static let lastResultKey = "emeraldHealthLastResult"

    let history: EmeraldHistory
    var observationTime: Date { now() }
    var routeName: String? { target?.name }
    private var asleep = false
    private var wakeDeadline: Date?
    private var pending: EmeraldHistory.Onset?
    private var healthyBaseline = false
    private var outage: EmeraldHistory.Onset?
    private var lastSample: Date?
    private var generation = 0
    private let preferences: UserDefaults?
    private let now: () -> Date
    private var probe: Probe?
    private var timer: Timer?
    private var attempt: UUID?
    private var target: Target?
    private var lastStart: Date?
    private var latest: APIResponseObservation.Event?
    private var latestWasManual = false
    private var lastReactivePassiveAt: TimeInterval?
    private var reactiveFailureProbe = false
    private var suppressedReactiveUntil: Date?
    private(set) var enabled: Bool
    var onChange: (() -> Void)?

    init(preferences: UserDefaults? = nil, history: EmeraldHistory = EmeraldHistory(), now: @escaping () -> Date = Date.init) {
        self.history = history
        self.preferences = preferences
        self.now = now
        enabled = preferences?.object(forKey: Self.enabledKey) as? Bool ?? false
        lastStart = (preferences?.object(forKey: Self.lastStartKey) as? Date).map { min($0, now()) }
    }

    var isStarted: Bool { probe != nil }

    func start(probe: @escaping Probe) {
        guard self.probe == nil else { return }
        self.probe = probe
        poll()
    }

    func stop() {
        breakContinuity("stop")
        probe = nil
        attempt = nil
        timer?.invalidate()
        timer = nil
    }

    func updateTarget(_ target: Target?) {
        guard self.target != target else { return }
        breakContinuity("route_change")
        self.target = target
        if let target { history.interrupt(target.name, at: now(), reason: "restart", fromLastSample: true) }
        if let saved = target.flatMap({ savedResult(for: $0) }) {
            latest = saved.event
            latestWasManual = saved.manual
        } else {
            latest = nil
            latestWasManual = false
        }
        poll()
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        if !enabled { breakContinuity("disabled") }
        self.enabled = enabled
        preferences?.set(enabled, forKey: Self.enabledKey)
        poll()
    }

    func snapshot() -> APIHealthSnapshot {
        let time = now().timeIntervalSince1970
        let freshLatest = latest.flatMap { $0.isFresh(at: time) ? $0 : nil }
        let confirming = enabled && pending != nil
        let phase: APIHealthSnapshot.Phase
        if attempt != nil || confirming { phase = .detecting }
        else if let freshLatest { phase = freshLatest.outcome == .completed ? .verified : .failed }
        else { phase = .unverified }
        return APIHealthSnapshot(
            phase: phase,
            observation: freshLatest.map { APIResponseObservation(latest: $0, lastFailure: nil, activity: nil) },
            checkedAt: freshLatest.map { Date(timeIntervalSince1970: $0.observedAt) },
            canCheck: canCheck,
            outageStartedAt: outage.flatMap { $0.known ? $0.first : nil },
            isConfirming: confirming,
            source: .active,
            isManualResult: freshLatest != nil ? latestWasManual : false
        )
    }

    private func elapsed(_ interval: TimeInterval) -> Bool {
        lastStart.map { now().timeIntervalSince($0) >= interval } ?? true
    }

    private func breakContinuity(_ reason: String, fromLastSample: Bool = false) {
        if let target { history.interrupt(target.name, at: now(), reason: reason, fromLastSample: fromLastSample) }
        generation += 1
        lastSample = nil
        pending = nil
        healthyBaseline = false
        outage = nil
        lastReactivePassiveAt = nil
        reactiveFailureProbe = false
        suppressedReactiveUntil = nil
    }

    func willSleep() {
        asleep = true
        breakContinuity("sleep")
        latest = nil
        latestWasManual = false
        refreshTimer()
    }

    func didWake() {
        if !asleep { breakContinuity("wake", fromLastSample: true) }
        asleep = false
        latest = nil
        latestWasManual = false
        wakeDeadline = now().addingTimeInterval(Self.wakeGrace)
        poll()
    }

    private var ready: Bool {
        probe != nil && target != nil && attempt == nil && !asleep && (wakeDeadline.map { now() >= $0 } ?? true)
    }

    private var canCheck: Bool { ready && pending == nil && elapsed(Self.manualCooldown) }

    func poll() {
        if ready, enabled {
            if let pending, now().timeIntervalSince(pending.first) >= Self.confirmationDelay {
                runProbe(source: "confirmation")
                return
            }
            if pending == nil && (wakeDeadline != nil || elapsed(Self.interval)) {
                runProbe(source: "automatic")
                return
            }
        }
        refreshTimer()
        onChange?()
    }

    func checkNow() {
        guard canCheck else { return }
        reactiveFailureProbe = false
        runProbe(source: "manual")
    }

    func observePassive(_ passive: APIHealthSnapshot) {
        guard enabled, ready, pending == nil, elapsed(Self.manualCooldown) else { return }
        let activeAt = latest?.observedAt ?? 0
        if outage == nil {
            guard suppressedReactiveUntil.map({ now() >= $0 }) ?? true else { return }
            let eventAt: TimeInterval?
            if passive.phase == .failed {
                eventAt = passive.observation?.confirmedResult?.observedAt ?? passive.observation?.latest.observedAt
            } else if passive.phase == .detecting, passive.observation?.activity?.outcome == .retrying {
                eventAt = passive.observation?.activity?.observedAt
            } else {
                eventAt = nil
            }
            if let eventAt, eventAt > activeAt, eventAt != lastReactivePassiveAt {
                lastReactivePassiveAt = eventAt
                reactiveFailureProbe = true
                runProbe(source: "automatic")
            }
            return
        }
        if passive.phase == .verified,
           let eventAt = passive.observation?.confirmedResult?.observedAt ?? passive.observation?.latest.observedAt,
           eventAt > activeAt, eventAt != lastReactivePassiveAt {
            lastReactivePassiveAt = eventAt
            reactiveFailureProbe = false
            runProbe(source: "automatic")
        }
    }

    private func runProbe(source: String) {
        guard let probe, let target else { return }
        if let lastSample, !(0...390).contains(now().timeIntervalSince(lastSample)) {
            breakContinuity("sampling_gap", fromLastSample: true)
        }
        let epoch = generation
        let monitored = enabled
        let isReactive = reactiveFailureProbe
        reactiveFailureProbe = false
        wakeDeadline = nil
        let id = UUID()
        let started = now()
        attempt = id
        lastStart = started
        preferences?.set(started, forKey: Self.lastStartKey)
        refreshTimer()
        onChange?()
        probe(target.name) { [weak self] result in
            guard let self, self.attempt == id else { return }
            self.attempt = nil
            guard self.target == target, self.generation == epoch else { self.poll(); return }
            let completed = self.now()
            if isReactive && result.outcome == .completed {
                self.suppressedReactiveUntil = completed.addingTimeInterval(Self.interval)
            }
            self.record(result, at: completed, route: target.name, source: source, monitored: monitored && self.enabled)
            let isManual = source == "manual"
            self.latestWasManual = isManual
            self.latest = APIResponseObservation.Event(
                observedAt: completed.timeIntervalSince1970,
                expiresAt: completed.timeIntervalSince1970 + Self.resultTTL,
                httpStatus: result.httpStatus, outcome: result.outcome
            )
            var saved: [String: Any] = ["name": target.name, "checkedAt": completed, "outcome": result.outcome.rawValue, "manual": isManual]
            saved["revision"] = target.revision
            saved["httpStatus"] = result.httpStatus
            self.preferences?.set(saved, forKey: Self.lastResultKey)
            self.refreshTimer()
            self.onChange?()
        }
    }

    private func record(_ result: Result, at date: Date, route: String, source: String, monitored: Bool) {
        var onset: EmeraldHistory.Onset?
        var disconnectionAt: Date?
        if monitored {
            let outageFailure = result.outcome.isOutageFailure
            if result.outcome == .completed {
                pending = nil
                outage = nil
                healthyBaseline = true
            } else if outageFailure {
                if outage != nil {
                    if source == "automatic" {
                        disconnectionAt = date
                    }
                } else if source == "confirmation", let pending {
                    onset = pending
                    disconnectionAt = pending.first
                    outage = pending
                    self.pending = nil
                } else if source != "confirmation" {
                    pending = .init(first: date, known: healthyBaseline, category: result.outcome.rawValue)
                }
            } else { pending = nil }
            lastSample = date
        }
        history.sample(route, at: date, result: result, source: source, monitored: monitored,
                       onset: onset, disconnectionAt: disconnectionAt,
                       disconnectionCategory: onset?.category ?? result.outcome.rawValue)
    }

    private func savedResult(for target: Target) -> (event: APIResponseObservation.Event, manual: Bool)? {
        guard let saved = preferences?.dictionary(forKey: Self.lastResultKey),
              saved["name"] as? String == target.name, saved["revision"] as? String == target.revision,
              let date = saved["checkedAt"] as? Date, date <= now(),
              now().timeIntervalSince(date) < Self.resultTTL,
              let outcome = (saved["outcome"] as? String).flatMap(APIResponseObservation.Event.Outcome.init)
        else { return nil }
        let event = APIResponseObservation.Event(observedAt: date.timeIntervalSince1970,
                                                 expiresAt: date.timeIntervalSince1970 + Self.resultTTL,
                                                 httpStatus: saved["httpStatus"] as? Int, outcome: outcome)
        return (event, saved["manual"] as? Bool ?? false)
    }

    private func refreshTimer() {
        timer?.invalidate()
        timer = nil
        guard probe != nil, target != nil, attempt == nil, !asleep else { return }
        let time = now()
        let next: Date
        if let wakeDeadline, wakeDeadline > time { next = wakeDeadline }
        else if enabled, let pending { next = pending.first.addingTimeInterval(Self.confirmationDelay) }
        else if let lastStart, lastStart.addingTimeInterval(Self.manualCooldown) > time {
            next = lastStart.addingTimeInterval(Self.manualCooldown)
        } else if enabled { next = lastStart?.addingTimeInterval(Self.interval) ?? time }
        else if let latest, latest.expiresAt > time.timeIntervalSince1970 {
            next = Date(timeIntervalSince1970: latest.expiresAt)
        } else { return }
        let timer = Timer(timeInterval: max(0.05, next.timeIntervalSince(time)), repeats: false) { [weak self] _ in
            self?.poll()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

struct APIHealthSnapshot {
    enum Phase: String {
        case verified = "已确认生成完成"
        case failed = "请求失败"
        case detecting = "检测中"
        case unverified = "未验证"
    }

    enum Source: Equatable {
        case active, passive
    }

    let phase: Phase
    let observation: APIResponseObservation?
    let checkedAt: Date?
    let canCheck: Bool
    var outageStartedAt: Date? = nil
    var isConfirming: Bool = false
    var source: Source = .active
    var isManualResult: Bool = false
    var note: String? = nil
}

enum APIHealthFusion {
    static let passiveFailureOverrideWindow: TimeInterval = 180

    static func combine(active: APIHealthSnapshot, passive: APIHealthSnapshot, now: Date) -> APIHealthSnapshot {
        let passiveAt = timestamp(for: passive)
        func wrappedPassive(note: String? = nil) -> APIHealthSnapshot {
            APIHealthSnapshot(
                phase: passive.phase,
                observation: passive.observation,
                checkedAt: passiveAt.map(Date.init(timeIntervalSince1970:)) ?? passive.checkedAt,
                canCheck: active.canCheck,
                outageStartedAt: nil,
                isConfirming: false,
                source: .passive,
                isManualResult: false,
                note: note
            )
        }

        if active.phase == .detecting { return active }
        if active.phase == .unverified {
            return passive.phase != .unverified ? wrappedPassive() : active
        }

        let activeAt = active.observation?.latest.observedAt ?? active.checkedAt?.timeIntervalSince1970 ?? 0

        if active.phase == .verified {
            if passive.phase == .failed, let pAt = passiveAt {
                if pAt > activeAt {
                    return wrappedPassive()
                }
                if now.timeIntervalSince1970 - pAt < passiveFailureOverrideWindow {
                    if !active.isManualResult {
                        return wrappedPassive(note: "探针正常，但最近 Codex 调用失败")
                    }
                    var updated = active
                    updated.note = "最近 Codex 请求曾异常"
                    return updated
                }
            }
            if passive.phase == .detecting, passive.observation?.activity?.outcome == .retrying, let pAt = passiveAt {
                if pAt > activeAt || (!active.isManualResult && now.timeIntervalSince1970 - pAt < passiveFailureOverrideWindow) {
                    return wrappedPassive()
                }
            }
            return active
        }

        if active.phase == .failed {
            if passive.phase == .verified, let pAt = passiveAt, pAt > activeAt {
                return wrappedPassive(note: "最近 Codex 请求已确认完成")
            }
            return active
        }

        return active
    }

    private static func timestamp(for snapshot: APIHealthSnapshot) -> TimeInterval? {
        switch snapshot.phase {
        case .detecting:
            return snapshot.observation?.activity?.observedAt ?? snapshot.observation?.latest.observedAt
        case .failed, .verified:
            return snapshot.observation?.confirmedResult?.observedAt ?? snapshot.observation?.latest.observedAt
        case .unverified:
            return nil
        }
    }
}

// Main-run-loop polling only launches the read-only helper when log files change.
final class APIHealthMonitor {
    typealias Reader = (@escaping ([String: APIResponseObservation]?) -> Void) -> Void

    struct FileVersion: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
    }

    private let logVersion: () -> [FileVersion?]
    private let now: () -> Date
    private var reader: Reader?
    private var version: [FileVersion?]?
    private var timer: Timer?
    private var connections: Set<String> = []
    private var observations: [String: APIResponseObservation] = [:]
    private var nextExpiry: TimeInterval?
    private var checkedAt: Date?
    private var activeScan: UUID?
    var onChange: (() -> Void)?

    init(now: @escaping () -> Date = Date.init, logVersion: @escaping () -> [FileVersion?] = APIHealthMonitor.logFileVersions) {
        self.now = now
        self.logVersion = logVersion
    }

    static func logFileVersions() -> [FileVersion?] {
        let configured = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? ""
        let home = configured.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            : URL(fileURLWithPath: NSString(string: configured).expandingTildeInPath, isDirectory: true)
        return ["logs_2.sqlite", "logs_2.sqlite-wal", "thread_history_1.sqlite", "thread_history_1.sqlite-wal"].map { name in
            let file = home.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            return FileVersion(inode: inode.uint64Value, size: size.uint64Value, modified: modified)
        }
    }

    func start(read: @escaping Reader) {
        guard reader == nil else { return }
        reader = read
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        reader = nil
        activeScan = nil
        version = nil
    }

    func updateConnections(_ names: Set<String>) {
        guard names != connections else { return }
        connections = names
        observations = observations.filter { names.contains($0.key) }
        updateExpiry()
        version = nil
        poll()
        onChange?()
    }

    func snapshot(for name: String) -> APIHealthSnapshot {
        let observation = observations[name]
        let time = now().timeIntervalSince1970
        let phase: APIHealthSnapshot.Phase
        if observation?.activity?.isFresh(at: time) == true {
            phase = .detecting
        } else if let result = observation?.confirmedResult, result.isFresh(at: time) {
            phase = result.outcome == .completed ? .verified : .failed
        } else {
            phase = .unverified
        }
        return APIHealthSnapshot(phase: phase, observation: observation, checkedAt: checkedAt,
                                 canCheck: reader != nil && connections.contains(name) && activeScan == nil,
                                 source: .passive)
    }

    func poll(force: Bool = false) {
        if let expiry = nextExpiry, expiry <= now().timeIntervalSince1970 {
            updateExpiry()
            onChange?()
        }
        guard let reader, activeScan == nil, !connections.isEmpty else { return }
        let currentVersion = logVersion()
        guard force || version != currentVersion else { return }
        let scan = UUID()
        activeScan = scan
        onChange?()
        let expected = connections
        reader { [weak self] result in
            guard let self, self.activeScan == scan else { return }
            self.activeScan = nil
            if expected == self.connections, let result {
                self.version = currentVersion
                self.observations = result.filter { expected.contains($0.key) }
                self.checkedAt = self.now()
                self.updateExpiry()
            }
            self.onChange?()
        }
    }

    private func updateExpiry() {
        let time = now().timeIntervalSince1970
        nextExpiry = observations.values.flatMap { [$0.confirmedResult, $0.activity].compactMap { $0?.expiresAt } }
            .filter { $0 > time }.min()
    }
}
