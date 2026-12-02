import AppKit
import SwiftUI

enum PopoverTile: Int, CaseIterable, Identifiable {
    case overview = 1, codex, antigravity

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .overview: return "概览"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var brand: PopoverBrand? {
        switch self {
        case .overview: return nil
        case .codex: return .openAI
        case .antigravity: return .antigravity
        }
    }

    var wakeService: PanelService? {
        switch self {
        case .codex: return .codex
        case .antigravity: return .antigravity
        case .overview: return nil
        }
    }
}

enum PopoverPage: Hashable {
    case main, wakeSettings, wakeRecords
    case resetCards(PopoverSubscription)
    case apiHealth(String)

    var title: String {
        switch self {
        case .main: return ""
        case .wakeSettings: return "定时与自动唤醒"
        case .wakeRecords: return "唤醒记录"
        case .resetCards: return "重置卡"
        case .apiHealth: return "API 连接状态"
        }
    }
}

enum PopoverAction {
    case selectTile(PopoverTile)
    case refresh, quit, moreSettings, statistics, manageAccounts
    case selectConnection(String)
    case renameCodex(String), recoverAntigravity
    case selectAntigravityAccount(String), renameAntigravity(String), enrollCurrentAntigravity
    case refreshAPIHistory
    case editSchedule, wakeRecords(PanelService), wakePeriod(PanelService, String)
    case toggleCodexWake(String, Bool)
    case setCodexWakeModel(String?, String?)
    case toggleAntigravityWake(Bool)
    case togglePoolWake(AntigravityPool, Bool)
    case setAntigravityWakeModel(AntigravityPool, String?)
    case refreshAntigravityWakeModels
    case dismissSwitchRecommendation(String)
}

struct PopoverSwitchChoice: Identifiable {
    let id: String
    let title: String
    let help: String
    let current: Bool
    let action: PopoverAction
    var health: APIHealthSnapshot.Phase? = nil
    var helpContainsEmail = false
}

/// The last verified subscription remains available while Codex uses an API.
struct PopoverSubscription: Hashable {
    static let preferenceKey = "popoverLastCodexSubscription"

    let name: String
    let email: String

    init(_ card: AccountCard) {
        name = card.name
        email = card.email
    }

    init?(stored: [String: Any]?) {
        guard let name = stored?["name"] as? String, let email = stored?["email"] as? String else { return nil }
        self.name = name
        self.email = email
    }

    var stored: [String: String] { ["name": name, "email": email] }

    func account(in snapshot: Snapshot) -> AccountCard? {
        snapshot.cards.first { Self($0) == self }
    }

    static func active(in snapshot: Snapshot) -> AccountCard? {
        guard snapshot.currentIsAPI != true else { return nil }
        return snapshot.cards.first { $0.name == snapshot.currentName }
    }

    static func displayed(in snapshot: Snapshot, last: Self?) -> AccountCard? {
        guard snapshot.currentIsAPI == true else { return active(in: snapshot) }
        return last?.account(in: snapshot)
            ?? snapshot.cards.first { $0.email.contains("@") }
            ?? snapshot.cards.first
    }
}

enum PopoverQuotaPeriod: String {
    case fiveHour = "5 小时"
    case weekly = "每周"
}

struct PopoverQuotaReading {
    var percent: Double? = nil
    var reset: Date? = nil
    var estimated = false
    var window: QuotaColorScale.Window = .fiveHour

    var displayPercent: Int? { QuotaColorScale.displayPercent(percent) }
    var percentText: String { displayPercent.map { "\($0)%" } ?? "–" }
    var fraction: Double { QuotaColorScale.fillFraction(percent) }
    var colorScale: QuotaColorScale { QuotaColorScale(displayPercent: displayPercent) }
    var warning: QuotaWarning? { QuotaWarning(scale: colorScale) }
    var resetHelp: String {
        reset.map { $0.formatted(.dateTime.year().month().day().hour().minute().second().timeZone(.specificName(.short))) }
            ?? "时间待确认"
    }

    func resetText(for period: PopoverQuotaPeriod, now: Date) -> String {
        if estimated { return "已重置 · 估算" }
        guard let reset else { return "" }
        if reset <= now { return "已到点" }
        return period == .fiveHour ? QuotaDisplayTime.compactRelativeResetText(until: reset, now: now)
            : QuotaDisplayTime.compactTimestamp(reset)
    }
}

struct PopoverQuotaPair {
    let fiveHour: PopoverQuotaReading
    let weekly: PopoverQuotaReading

    var readings: [PopoverQuotaReading] { [fiveHour, weekly] }
    var desktopQuota: DesktopCardQuota { .init(fiveHour: fiveHour.percent, weekly: weekly.percent) }
    var summary: String { "5h \(fiveHour.percentText)  ·  周 \(weekly.percentText)" }

    init(codex quota: QuotaSnapshot?, now: Date) {
        func reading(_ minutes: Int, colorWindow: QuotaColorScale.Window) -> PopoverQuotaReading {
            guard let quota, let window = quota.windows.first(where: { $0.minutes == minutes }) else { return .init() }
            return PopoverQuotaReading(percent: window.displayedPercent(updatedAt: quota.updatedAt, now: now),
                                       reset: window.resetsAt.map(Date.init(timeIntervalSince1970:)),
                                       estimated: window.estimatedReset(updatedAt: quota.updatedAt, now: now), window: colorWindow)
        }
        fiveHour = reading(300, colorWindow: .fiveHour)
        weekly = reading(10080, colorWindow: .weekly)
    }

    init(pool: AntigravityPool, quota: AntigravityQuotaSnapshot?, now: Date) {
        func reading(_ window: String, colorWindow: QuotaColorScale.Window) -> PopoverQuotaReading {
            guard let quota, let bucket = pool.group(in: quota)?.primaryBucket(window) else { return .init() }
            return PopoverQuotaReading(percent: bucket.displayedPercent(fetchedAt: quota.fetchedAt, now: now),
                                       reset: bucket.resetTime,
                                       estimated: bucket.estimatedReset(fetchedAt: quota.fetchedAt, now: now), window: colorWindow)
        }
        fiveHour = reading("5h", colorWindow: .fiveHour)
        weekly = reading("weekly", colorWindow: .weekly)
    }
}

struct PopoverEmeraldStatus {
    var connection: APIConnection? = nil
    var health: APIHealthSnapshot? = nil
    var week: EmeraldBin? = nil
    var automatic = false

    var phase: APIHealthSnapshot.Phase { health?.phase ?? .unverified }
    var availability: String { week?.availability.map { String(format: "%.1f%%", $0 * 100) } ?? "–" }
    var disconnections: String { week.map { "\($0.count) 次" } ?? "–" }

    private var isDisconnected: Bool {
        let outcome = health?.observation?.confirmedResult?.outcome ?? health?.observation?.latest.outcome
        return phase == .failed && (outcome?.isOutageFailure == true)
    }

    var status: String {
        switch phase {
        case .verified: return "已连通"
        case .detecting:
            if health?.isConfirming == true { return "复检中…" }
            if health?.source == .passive && health?.observation?.activity?.outcome == .retrying { return "重试中…" }
            return "检测中…"
        case .failed:
            if health?.source == .passive { return "调用失败" }
            return isDisconnected ? "已断连" : "检测失败"
        case .unverified: return "未检测"
        }
    }

    private func outageDuration(now: Date) -> String? {
        guard isDisconnected, let start = health?.outageStartedAt, start <= now else { return nil }
        let minutes = Int(now.timeIntervalSince(start) / 60)
        return minutes == 0 ? "持续 <1m" : "持续 \(minutes)m"
    }

    func inlineStatus(now: Date) -> String {
        let detail: String?
        switch phase {
        case .verified:
            detail = health?.checkedAt.map { QuotaDisplayTime.updatedClockString($0) }
        case .failed:
            if health?.source == .passive {
                detail = health?.checkedAt.map { QuotaDisplayTime.updatedClockString($0) }
            } else {
                detail = outageDuration(now: now)
            }
        case .detecting, .unverified:
            detail = nil
        }
        return [status, detail].compactMap { $0 }.joined(separator: " · ")
    }

    private var probeModelSummary: String? {
        let model = connection?.probeModel
        let effort = connection?.probeReasoningEffort
        if let model, let effort { return "检测模型 \(model) (\(effort))" }
        if let model { return "检测模型 \(model)" }
        if let effort { return "检测推理 \(effort)" }
        return nil
    }

    func helpText(current: Bool, now: Date) -> String {
        let latest = health?.checkedAt.map(QuotaDisplayTime.compactTimestamp) ?? "–"
        let cadence = "每 \(Int(EmeraldHealthMonitor.interval / 60)) 分钟"
        let timeLabel = health?.source == .passive ? "最近调用 \(latest)" : "最近检测 \(latest)"
        let outcomeLabel = health?.observation?.confirmedResult?.resultLabel ?? health?.observation?.latest.resultLabel
        return ["\(connection?.title ?? "监控连接") · \(status)", current ? "当前路由" : nil, outageDuration(now: now),
                timeLabel, outcomeLabel, health?.note, "本周可用率 \(availability)",
                "确认断连 \(disconnections)", automatic ? "自动检测 · \(cadence)" : "自动检测已关闭 · 启用后\(cadence)",
                probeModelSummary]
            .compactMap { $0 }.joined(separator: "\n")
    }
}

struct PopoverData {
    var snapshot = Snapshot()
    var subscription: AccountCard? = nil
    var refreshingCodex = false
    var canRefreshCodex = true
    var codexError: String? = nil
    var switchingConnection: String? = nil
    var connectionFeedback: String? = nil
    var connectionHint: String? = nil
    var canSwitchCodex = true
    var canRenameCodex = true
    var apiHealth: [String: APIHealthSnapshot] = [:]
    var emerald = PopoverEmeraldStatus()

    var antigravityState: AntigravityQuotaState? = nil
    var antigravityProfiles: [AntigravityProfileSummary] = []
    var switchingAntigravityID: String? = nil
    var canSwitchAntigravity = true
    var canRenameAntigravity = true
    var antigravityAvailable = false
    var refreshingAntigravity = false
    var antigravityActionStatus: String? = nil

    var savingSchedule = false
    var updatingCodexWake: String? = nil
    var updatingCodexWakeModel = false
    var updatingAntigravityWake: String? = nil
    var refreshingAntigravityWakeModels = false
    var codexWakeFeedback: [String: String] = [:]
    var antigravityWakeFeedback: String? = nil
    var readingDetails = false
    var waking = false
    var paceForecasts: [String: QuotaPaceForecast] = [:]
    var codexRecommendation: SmartSwitchRecommendation? = nil
    var providerStatuses: [String: ProviderServiceStatus] = [:]

    func providerStatus(for tile: PopoverTile) -> ProviderServiceStatus? {
        switch tile {
        case .codex: return providerStatuses["codex"]
        case .antigravity: return providerStatuses["antigravity"]
        case .overview: return nil
        }
    }

    func pace(service: String, accountID: String, window: String) -> QuotaPaceForecast? {
        paceForecasts[QuotaPaceTracker.seriesKey(service: service, accountID: accountID, window: window)]
    }

    var currentAPI: APIConnection? {
        guard snapshot.currentIsAPI == true else { return nil }
        return apiConnections.first { $0.name == snapshot.currentName }
    }

    var apiConnections: [APIConnection] { snapshot.apiConnections ?? [] }

    func isEmerald(_ connection: APIConnection) -> Bool { connection.name == emerald.connection?.name }

    func health(for connection: APIConnection) -> APIHealthSnapshot? {
        isEmerald(connection) ? emerald.health : apiHealth[connection.name]
    }

    var activeCodexName: String? { snapshot.currentIsAPI == true ? nil : snapshot.currentName }

    var activeAntigravityProfile: AntigravityProfileSummary? {
        antigravityProfiles.first(where: \.isCurrent) ?? antigravityProfiles.first
    }

    var codexCards: [AccountCard] { snapshot.cards }

    func codexTitle(_ account: AccountCard) -> String {
        let custom = account.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = account.email.contains("@") ? account.email.components(separatedBy: "@").first : nil
        return (custom?.isEmpty == false ? custom : nil) ?? username ?? account.name
    }

    func quickSwitchChoices(for tile: PopoverTile) -> [PopoverSwitchChoice] {
        switch tile {
        case .overview:
            return []
        case .antigravity:
            guard antigravityProfiles.count > 1 else { return [] }
            return antigravityProfiles.map { profile in
                PopoverSwitchChoice(
                    id: "quick-agy-\(profile.id)",
                    title: profile.effectiveTitle,
                    help: profile.email ?? profile.effectiveTitle,
                    current: profile.isCurrent,
                    action: .selectAntigravityAccount(profile.id),
                    helpContainsEmail: profile.email?.contains("@") == true
                )
            }
        case .codex:
            let selectedRoute = currentAPI?.name
            let subscriptions = codexCards.map { account in
                PopoverSwitchChoice(id: "quick-codex-\(account.name)", title: codexTitle(account), help: account.email,
                                    current: activeCodexName == account.name, action: .selectConnection(account.name),
                                    helpContainsEmail: account.email.contains("@"))
            }
            let routes = apiConnections.map { connection in
                let phase = health(for: connection)?.phase ?? .unverified
                let help = ["\(connection.title) · \(phase.label)", connection.url ?? connection.host, connectionHint]
                    .compactMap { $0 }.joined(separator: "\n")
                return PopoverSwitchChoice(id: "quick-api-\(connection.name)", title: connection.title,
                                           help: help, current: selectedRoute == connection.name,
                                           action: .selectConnection(connection.name), health: phase)
            }
            return subscriptions + routes
        }
    }

    func antigravityQuota(_ pool: AntigravityPool, now: Date) -> PopoverQuotaPair {
        PopoverQuotaPair(pool: pool, quota: activeAntigravitySnapshot, now: now)
    }

    private var activeAntigravitySnapshot: AntigravityQuotaSnapshot? {
        guard let state = antigravityState,
              state.status != .authenticationRequired,
              state.status != .cliUnavailable else { return nil }
        return state.snapshot
    }

    func lowestQuota(for tile: PopoverTile, now: Date) -> PopoverQuotaReading {
        let readings: [PopoverQuotaReading]
        switch tile {
        case .overview:
            return .init()
        case .codex:
            let account = snapshot.currentIsAPI == true ? subscription : PopoverSubscription.active(in: snapshot)
            readings = PopoverQuotaPair(codex: account?.quota, now: now).readings
        case .antigravity:
            readings = AntigravityPool.allCases.flatMap { antigravityQuota($0, now: now).readings }
        }
        return readings.filter { $0.percent != nil }
            .min { ($0.percent ?? 100) < ($1.percent ?? 100) } ?? .init()
    }

    func statusItemLowestQuota(for tile: PopoverTile, antigravityPool: DesktopAntigravityPool, now: Date) -> Double? {
        var lowest: [Double] = []
        if tile != .antigravity, let codex = PopoverSubscription.active(in: snapshot), codex.hasOAuthIdentity {
            lowest += PopoverQuotaPair(codex: codex.quota, now: now).readings.compactMap(\.percent).filter(\.isFinite)
        }
        if tile != .codex, let quota = activeAntigravitySnapshot {
            let gemini = PopoverQuotaPair(pool: .gemini, quota: quota, now: now).desktopQuota
            let claude = PopoverQuotaPair(pool: .claudeGPT, quota: quota, now: now).desktopQuota
            if let percent = antigravityPool.reading(gemini: gemini, claude: claude).quota.lowest {
                lowest.append(percent)
            }
        }
        return lowest.min()
    }

    var canRefreshAntigravity: Bool { antigravityActionStatus == nil && !refreshingAntigravity }

    func switchFeedback(for tile: PopoverTile) -> String? {
        switch tile {
        case .overview: return antigravityActionStatus ?? connectionFeedback
        case .codex:
            return connectionFeedback ?? (snapshot.currentIsAPI == true && currentAPI == nil ? "路由：外部 API" : nil)
        case .antigravity: return antigravityActionStatus
        }
    }

    func updatedAt(for tile: PopoverTile) -> Date? {
        let codexDate = codexCards.compactMap { $0.quota?.updatedAt }.max().map(Date.init(timeIntervalSince1970:))
        let antigravityDate = antigravityState?.snapshot?.fetchedAt
        switch tile {
        case .overview: return [codexDate, antigravityDate, emerald.health?.checkedAt].compactMap { $0 }.max()
        case .codex: return codexDate
        case .antigravity: return antigravityDate
        }
    }

    func readError(for tile: PopoverTile) -> String? {
        switch tile {
        case .overview: return nil
        case .codex:
            if let codexError { return codexError }
            if let error = subscription?.quota?.error, !error.isEmpty { return error }
            return nil
        case .antigravity:
            guard antigravityState?.lastError != nil else { return nil }
            return AntigravityQuotaPresentation(state: antigravityState, isRefreshing: false).connectionStatus.help
        }
    }

    func updateText(for tile: PopoverTile, now: Date) -> String {
        let error = readError(for: tile)
        if let date = updatedAt(for: tile) {
            let clock = QuotaDisplayTime.updatedClockString(date)
            if error != nil { return "缓存 · \(clock)" }
            return now.timeIntervalSince(date) < 60 ? "刚刚更新" : clock + " 更新"
        }
        if isRefreshing(tile) { return "更新中…" }
        return error == nil ? "尚无更新记录" : "更新失败"
    }

    func canRefresh(_ tile: PopoverTile) -> Bool {
        switch tile {
        case .overview: return canRefreshCodex || canRefreshAntigravity
        case .codex: return canRefreshCodex
        case .antigravity: return canRefreshAntigravity
        }
    }

    func isRefreshing(_ tile: PopoverTile) -> Bool {
        switch tile {
        case .overview: return refreshingCodex || refreshingAntigravity
        case .codex: return refreshingCodex
        case .antigravity: return refreshingAntigravity
        }
    }

    var wakeTimes: [String] { snapshot.targetTimes ?? snapshot.targetTime.map { [$0] } ?? [] }
    var wakeZone: TimeZone? { snapshot.targetTimezone.flatMap(TimeZone.init(identifier:)) }
    var wakeZoneLabel: String { wakeZone.map(QuotaDisplayTime.zoneLabel) ?? "时区待确认" }
    var canEditSchedule: Bool { !savingSchedule && wakeZone != nil }
    var canReadRecords: Bool { !readingDetails && !waking }

    func today(_ service: PanelService) -> TodayStatus? {
        service == .antigravity ? snapshot.agyWake?.today : snapshot.today
    }

    func period(_ time: String, for service: PanelService) -> PeriodStatus {
        if (snapshot.disabledTargetTimes ?? []).contains(time) {
            return PeriodStatus(time: time, state: "disabled", text: "已停用")
        }
        return today(service)?.periods?.first { $0.time == time }
            ?? PeriodStatus(time: time, state: "pending", text: "待执行")
    }

    func wakeModel(_ pool: AntigravityPool) -> String? {
        guard snapshot.agyWake?.enabled == true else { return nil }
        return snapshot.agyWake?.targets.first {
            $0.accountID == AntigravityQuotaSnapshot.currentAccountID && $0.pool == pool.wakeKey
        }?.model ?? snapshot.agyWake?.targets.first { $0.pool == pool.wakeKey }?.model
    }

    var codexWakeModelOptions: [WakeModelOption] { snapshot.codexWakeModels ?? [] }

    var codexWakeModelLabel: String {
        if let explicit = snapshot.codexWakeModel, !explicit.isEmpty { return explicit }
        if let effective = snapshot.effectiveCodexWakeModel, !effective.isEmpty { return "自动最轻 (\(effective))" }
        return "自动最轻"
    }

    var codexWakeEffortLabel: String {
        if let explicit = snapshot.codexWakeReasoningEffort, !explicit.isEmpty { return explicit }
        return "最低 (\(snapshot.effectiveCodexWakeReasoningEffort ?? "low"))"
    }

    var codexWakeAvailableEfforts: [String] {
        let activeSlug = snapshot.codexWakeModel ?? snapshot.effectiveCodexWakeModel
        if let match = codexWakeModelOptions.first(where: { $0.slug == activeSlug }), !match.efforts.isEmpty {
            return match.efforts
        }
        return ["low", "medium", "high"]
    }

    func antigravityWakeModelOptions(for pool: AntigravityPool) -> [AntigravityWakeModelOption] {
        (snapshot.agyWake?.models ?? []).filter { $0.pool == pool.wakeKey }
    }

    func recommendedAntigravityWakeModel(for pool: AntigravityPool) -> String {
        snapshot.agyWake?.recommendedModels?[pool.wakeKey]
            ?? (pool == .gemini ? "gemini-4-hydrogen-low" : "claude-sonnet-5-5-low")
    }

    func configuredAntigravityWakeModel(for pool: AntigravityPool) -> String? {
        snapshot.agyWake?.configuredModels?[pool.wakeKey]
    }

    func antigravityWakeModelLabel(for pool: AntigravityPool) -> String {
        if let configured = configuredAntigravityWakeModel(for: pool), !configured.isEmpty {
            return configured
        }
        return "自动最轻 (\(recommendedAntigravityWakeModel(for: pool)))"
    }
}

struct PopoverSelection: Hashable {
    var tile: PopoverTile = .overview
    var page: PopoverPage = .main
}

private struct PopoverDisplayOrder {
    private var ids: [String]

    init(preferred: [String] = []) {
        var seen = Set<String>()
        ids = preferred.filter { seen.insert($0).inserted }
    }

    mutating func arrange<Element>(_ values: [Element], by id: KeyPath<Element, String>) -> [Element] {
        var byID = Dictionary(values.map { ($0[keyPath: id], $0) }, uniquingKeysWith: { first, _ in first })
        let known = ids.compactMap { byID.removeValue(forKey: $0) }
        let newIDs = byID.keys.sorted()
        // Keep the slots of identities that disappear temporarily during a refresh.
        ids.append(contentsOf: newIDs)
        return known + newIDs.compactMap { byID[$0] }
    }
}

final class PopoverViewModel: ObservableObject {
    @Published private(set) var selection = PopoverSelection()
    @Published private var displayData = PopoverData()
    @Published var now = Date()
    @Published var palette = PopoverPalette.ocean
    @Published var width = PopoverHost.preferredWidth
    @Published var heightLimit = PopoverHost.maximumHeight

    private var codexOrder: PopoverDisplayOrder
    private var routeOrder = PopoverDisplayOrder()

    var data: PopoverData {
        get { displayData }
        set {
            var update = newValue
            update.snapshot.cards = codexOrder.arrange(update.snapshot.cards, by: \.name)
            if let routes = update.snapshot.apiConnections {
                update.snapshot.apiConnections = routeOrder.arrange(routes, by: \.name)
            }
            displayData = update
        }
    }

    init(projectRoot: URL? = PopoverViewModel.projectRoot) {
        codexOrder = PopoverDisplayOrder(preferred: Self.configuredCodexAccounts(in: projectRoot).map(\.name))
    }

    static var projectRoot: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    struct ConfiguredCodexAccount: Decodable {
        let name: String
        let codex_home: String?
    }

    static func configuredCodexAccounts(in root: URL?) -> [ConfiguredCodexAccount] {
        struct Config: Decodable {
            let accounts: [ConfiguredCodexAccount]?
        }
        guard let config = root?.appendingPathComponent("config", isDirectory: true) else { return [] }
        for filename in ["local.json", "defaults.json"] {
            guard let contents = try? Data(contentsOf: config.appendingPathComponent(filename)),
                  let order = (try? JSONDecoder().decode(Config.self, from: contents))?.accounts else { continue }
            return order
        }
        return []
    }

    var compactHeight: Bool { heightLimit < 380 }

    var onAction: (PopoverAction) -> Void = { _ in }
    var resetDetails: (PopoverSubscription) -> BankedResetDetails? = { _ in nil }

    func select(_ tile: PopoverTile) {
        let changed = tile != selection.tile
        if changed || selection.page != .main { selection = PopoverSelection(tile: tile) }
        if changed { onAction(.selectTile(tile)) }
    }

    func open(_ page: PopoverPage) {
        guard page != selection.page else { return }
        selection.page = page
    }

    func showRecords() {
        if let service = selection.tile.wakeService { onAction(.wakeRecords(service)) }
        else { open(.wakeRecords) }
    }

    func refresh() {
        if data.canRefresh(selection.tile) { onAction(.refresh) }
    }
}

extension AntigravityPool {
    var wakeKey: String { self == .gemini ? "gemini" : "claude_gpt" }
}
