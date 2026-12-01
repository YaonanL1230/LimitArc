import Foundation

enum ProviderIncidentSeverity: String, Equatable {
    case operational
    case minor
    case major
    case critical

    var shortLabel: String {
        switch self {
        case .operational: return "正常"
        case .minor: return "官方部分降级"
        case .major: return "官方服务异常"
        case .critical: return "官方严重故障"
        }
    }
}

struct ProviderServiceStatus: Equatable {
    let service: String
    let severity: ProviderIncidentSeverity
    let summary: String
    let statusURL: URL
    let checkedAt: Date

    var hasIssue: Bool { severity != .operational }
}

enum ProviderStatusParser {
    static let openAIStatusPage = URL(string: "https://status.openai.com")!
    static let openAISummaryURL = URL(string: "https://status.openai.com/api/v2/summary.json")!
    static let googleStatusPage = URL(string: "https://status.cloud.google.com")!
    static let googleIncidentsURL = URL(string: "https://status.cloud.google.com/incidents.json")!

    private struct StatuspageSummary: Decodable {
        struct Status: Decodable {
            let indicator: String
            let description: String?
        }
        struct Incident: Decodable {
            let name: String
            let status: String?
        }
        let status: Status
        let incidents: [Incident]?
    }

    private struct GoogleIncident: Decodable {
        let external_desc: String?
        let service_name: String?
        let severity: String?
        let end: String?
    }

    static func parseOpenAISummary(_ data: Data, now: Date = Date()) -> ProviderServiceStatus? {
        guard let decoded = try? JSONDecoder().decode(StatuspageSummary.self, from: data) else { return nil }
        let indicator = decoded.status.indicator.lowercased()
        let severity: ProviderIncidentSeverity
        switch indicator {
        case "none": severity = .operational
        case "minor", "maintenance": severity = .minor
        case "major": severity = .major
        case "critical": severity = .critical
        default: severity = .minor
        }
        let activeIncident = decoded.incidents?.first(where: {
            let s = ($0.status ?? "").lowercased()
            return s != "resolved" && s != "postmortem"
        })?.name
        let summary = activeIncident ?? decoded.status.description ?? severity.shortLabel
        return ProviderServiceStatus(
            service: "codex",
            severity: severity,
            summary: summary,
            statusURL: openAIStatusPage,
            checkedAt: now
        )
    }

    static func parseGoogleIncidents(_ data: Data, now: Date = Date()) -> ProviderServiceStatus? {
        guard let decoded = try? JSONDecoder().decode([GoogleIncident].self, from: data) else { return nil }
        let aiKeywords = ["gemini", "vertex", "ai ", "generative", "identity", "oauth", "antigravity"]
        let active = decoded.filter { incident in
            let ended = (incident.end ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard ended.isEmpty else { return false }
            let haystack = "\(incident.service_name ?? "") \(incident.external_desc ?? "")".lowercased()
            return aiKeywords.contains { haystack.contains($0) }
        }
        guard let first = active.first else {
            return ProviderServiceStatus(
                service: "antigravity",
                severity: .operational,
                summary: "All monitored Google AI services operational",
                statusURL: googleStatusPage,
                checkedAt: now
            )
        }
        let sevRaw = (first.severity ?? "").lowercased()
        let severity: ProviderIncidentSeverity = sevRaw == "high" ? .major : .minor
        let summary = [first.service_name, first.external_desc]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "：")
        return ProviderServiceStatus(
            service: "antigravity",
            severity: severity,
            summary: summary.isEmpty ? severity.shortLabel : summary,
            statusURL: googleStatusPage,
            checkedAt: now
        )
    }
}

final class ProviderStatusMonitor {
    static let interval: TimeInterval = 300
    static let requestTimeout: TimeInterval = 10

    private(set) var statuses: [String: ProviderServiceStatus] = [:]
    var onChange: (() -> Void)?

    private var timer: Timer?
    private let session: URLSession
    private var inFlight = false

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.requestTimeout
        config.timeoutIntervalForResource = Self.requestTimeout
        session = URLSession(configuration: config)
    }

    func start() {
        guard timer == nil else { return }
        poll()
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func poll() {
        guard !inFlight else { return }
        inFlight = true
        let group = DispatchGroup()
        let lock = NSLock()
        var updated: [String: ProviderServiceStatus] = [:]

        func fetch(_ url: URL, key: String, parse: @escaping (Data) -> ProviderServiceStatus?) {
            group.enter()
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = Self.requestTimeout
            session.dataTask(with: request) { data, response, _ in
                defer { group.leave() }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data, let parsed = parse(data) else { return }
                lock.withLock { updated[key] = parsed }
            }.resume()
        }

        fetch(ProviderStatusParser.openAISummaryURL, key: "codex") { ProviderStatusParser.parseOpenAISummary($0) }
        fetch(ProviderStatusParser.googleIncidentsURL, key: "antigravity") { ProviderStatusParser.parseGoogleIncidents($0) }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.inFlight = false
            var changed = false
            for (key, value) in updated {
                if self.statuses[key] != value {
                    self.statuses[key] = value
                    changed = true
                }
            }
            if changed { self.onChange?() }
        }
    }
}
