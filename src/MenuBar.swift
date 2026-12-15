import AppKit
import CoreGraphics
import SwiftUI
import WidgetKit

final class MenuApp: NSObject, NSApplicationDelegate {
    var item: NSStatusItem! {
        didSet { configureStatusItem() }
    }
    private var statusItemIcon = StatusItemIcon.normal
    let panelModel: PopoverViewModel
    lazy var panelHost: PopoverHost = {
        let host = PopoverHost(model: panelModel, visibleFrame: { [weak self] in self?.triggerVisibleFrame })
        host.popover.appearance = panelAppearance.nativeAppearance
        host.onPresented = { [weak self] in
            self?.refreshEmeraldWeek()
            self?.publishPopover()
        }
        return host
    }()
    var popover: NSPopover { panelHost.popover }
    var selectedService: PanelService { panelModel.selection.tile.wakeService ?? .codex }
    private var lastSubscription: PopoverSubscription?
    private static let panelAppearanceKey = "panelAppearance"
    private static let panelPaletteKey = "panelPalette"
    private let preferences: UserDefaults
    var panelAppearance: PopoverAppearanceMode {
        preferences.string(forKey: Self.panelAppearanceKey).flatMap(PopoverAppearanceMode.init) ?? .system
    }
    private var loginBridgeTimer: Timer?
    private(set) var codexPollTimer: Timer?
    var codexPollSeconds: Int {
        QuotaPollInterval.codexSeconds.storedValue(in: preferences) ?? QuotaPollInterval.codexSeconds.defaultValue
    }
    private var antigravityPollTimer: Timer?
    private var antigravityPollScheduleTask: Task<Void, Never>?
    private var antigravityPollScheduleGeneration: UInt64 = 0
    private(set) var nextScheduledAntigravityPollDate: Date?
    private(set) var nextScheduledAntigravityPollInterval: TimeInterval?
    var antigravityPollMinutes: Int {
        QuotaPollInterval.antigravityMinutes.storedValue(in: preferences) ?? QuotaPollInterval.antigravityMinutes.defaultValue
    }
    var configuredAntigravityPollInterval: TimeInterval? {
        QuotaPollInterval.antigravityMinutes.storedValue(in: preferences).map { TimeInterval($0 * 60) }
    }
    let antigravityProvider: GoogleAntigravityQuotaProvider
    var agyActionStatus: String?
    var agyFeedbackMessage: String?
    var agyFeedbackGeneration: UInt64 = 0
    var updatingAgyWakeKey: String?
    var agyWakeFeedback: String?
    var agyActionBusy: Bool { agyActionStatus != nil || switchingAntigravityID != nil }
    var agyGeneration = 0
    var agyManualRefreshPending = false
    var agyRefreshingAutomatically = false
    var antigravityManualRefreshOnly: Bool {
        preferences.object(forKey: "antigravityManualRefreshOnly") as? Bool ?? true
    }
    let antigravityStore: AntigravityAccountStore?
    var antigravityProfiles: [AntigravityProfileSummary] = []
    var switchingAntigravityID: String? = nil
    var agyEnrollTask: Task<Void, Never>? = nil
    var antigravityState: AntigravityQuotaState? {
        didSet { hasWidgetAntigravityData = true }
    }
    var antigravityRefreshTask: Task<Void, Never>?
    var antigravityReading = false
    private let menuVisibleFrame: (NSStatusBarButton?) -> NSRect?
    private var triggerVisibleFrame: NSRect? { menuVisibleFrame(item?.button) }
    var handlingBankedReset = false
    let apiHealthMonitor: APIHealthMonitor
    private(set) var statisticsWindow: NSWindow?
    private var statisticsModel: EmeraldStatisticsModel?
    private var statisticsDayTimer: Timer?
    var accountManagerWindow: NSWindow?
    var accountManagerModel: AccountManagerModel?
    let emeraldHealthMonitor: EmeraldHealthMonitor
    private var emeraldWeek: EmeraldBin?
    var root = ""
    var python = ""
    var refreshing = false
    var refreshingQuota = false
    // Every quota response includes a full status snapshot. Keep only the broadest
    // follow-up read so an older status reply cannot undo a newer quota reading.
    private struct CodexRead {
        enum Scope: Int { case status, current, all }
        var scope: Scope
        var force = false

        mutating func include(_ other: Self) {
            if other.scope.rawValue > scope.rawValue { scope = other.scope }
            force = force || other.force
        }
    }
    private var pendingCodexRead: CodexRead?
    var quotaRefreshError: String?
    var waking = false
    var updatingSchedule = false
    var updatingCodexWakeModel = false
    var refreshingAgyWakeModels = false
    var authorizing = false
    var updatingLogin = false
    var updatingAccount = false
    var updatingAccountName: String?
    var accountFeedback: [String: String] = [:]
    var readingDetails = false
    var renamingAccount: String?
    var switchingAccount: String? = nil
    var lastSwitchNeedsReopenHint = false
    var switchSuccessTimer: Timer?
    var connectionSwitchError: String?
    var identityGeneration = 0
    var resetTimer: Timer?
    let loginBridge = LoginBridge()
    let backendDaemon = BackendDaemon()
    let providerStatusMonitor = ProviderStatusMonitor()
    private let backendLock = NSLock()
    private var activeBackends: [ObjectIdentifier: Process] = [:]
    private var systemAsleep = false
    private var displayAsleep = false
    private var screenLocked = false
    private var wakeRefreshWorkItem: DispatchWorkItem?
    private var antigravityResumeWorkItem: DispatchWorkItem?
    var antigravityResumeDelay: TimeInterval = 5
    var isAntigravityAutoPollSuspended: Bool {
        systemAsleep || displayAsleep || screenLocked
    }
    var errorReporter: ((String, String) -> Void)?
    var paceTracker = QuotaPaceTracker()
    let paceCacheURL: URL?
    let notificationManager: NotificationManager
    var dismissedSwitchRecommendations: Set<String> = []
    var message = ""
    private lazy var widgetSnapshotStore = WidgetSnapshotStore.shared
    private var hasWidgetCodexData = false
    private var hasWidgetAntigravityData = false
    private var pendingDesktopTab: DesktopCardTab?
    lazy var desktopCard = DesktopCardController(
        preferences: preferences,
        refresh: { [weak self] in
            self?.manualRefreshQuota(for: .overview)
        },
        switchAccount: { [weak self] tab, id in
            if tab == .codex { self?.switchAccount(id) }
        },
        openAccountManager: { [weak self] in self?.openAccountManager() },
        visibleAccountsChanged: { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.refreshDesktopCardAccounts() }
        },
        onAntigravityPoolChanged: { [weak self] in self?.updateStatusItemIcon() },
        onSettingsChanged: { [weak self] in self?.syncUI() },
        open: { [weak self] tab in self?.openDesktopTab(tab) }
    )

    private var publishBatchDepth = 0
    private var publishDeferred = false

    func withBatchedPublish(_ body: () -> Void) {
        publishBatchDepth += 1
        defer {
            publishBatchDepth -= 1
            if publishBatchDepth == 0 && publishDeferred {
                publishDeferred = false
                publishPopover()
            }
        }
        body()
    }

    var snapshot = Snapshot() {
        didSet {
            withBatchedPublish {
                hasWidgetCodexData = true
                if oldValue.currentName != snapshot.currentName || oldValue.currentIsAPI != snapshot.currentIsAPI {
                    lastSwitchNeedsReopenHint = false
                    switchSuccessTimer?.invalidate()
                    switchSuccessTimer = nil
                    connectionSwitchError = nil
                }
                if let account = PopoverSubscription.active(in: snapshot) {
                    let selection = PopoverSubscription(account)
                    if selection != lastSubscription {
                        lastSubscription = selection
                        preferences.set(selection.stored, forKey: PopoverSubscription.preferenceKey)
                    }
                }
                observeCodexPace(snapshot)
                observeCodexNotifications(snapshot)
                updateHealthConnections()
                publishPopover()
            }
        }
    }

    static func parseSessionScreenLocked(_ session: [String: Any]?) -> Bool {
        guard let raw = session?["CGSSessionScreenIsLocked"] else { return false }
        if let flag = raw as? Bool { return flag }
        if let number = raw as? NSNumber { return number.boolValue }
        return false
    }

    static func currentSessionScreenLocked() -> Bool {
        parseSessionScreenLocked(CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    static func currentMainDisplayAsleep() -> Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    init(antigravityProvider: GoogleAntigravityQuotaProvider? = nil,
         antigravityStore: AntigravityAccountStore? = nil,
         preferences: UserDefaults = .standard,
         apiHealthMonitor: APIHealthMonitor = APIHealthMonitor(),
         emeraldHealthMonitor: EmeraldHealthMonitor? = nil,
         initialScreenLocked: Bool? = nil,
         initialDisplayAsleep: Bool? = nil,
         menuVisibleFrame: @escaping (NSStatusBarButton?) -> NSRect? = {
             $0?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
         }) {
        self.menuVisibleFrame = menuVisibleFrame
        let projectRoot = Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String
        let rootURL = projectRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let isUITesting = Bundle.main.object(forInfoDictionaryKey: "LimitArcUITesting") as? Bool == true
        self.screenLocked = initialScreenLocked ?? (isUITesting ? false : Self.currentSessionScreenLocked())
        self.displayAsleep = initialDisplayAsleep ?? (isUITesting ? false : Self.currentMainDisplayAsleep())
        if let antigravityStore {
            self.antigravityStore = antigravityStore
        } else if let rootURL, !isUITesting {
            self.antigravityStore = AntigravityAccountStore(rootURL: rootURL)
        } else {
            self.antigravityStore = nil
        }
        let paceURL = rootURL?.appendingPathComponent(".local/state/quota-pace.json")
        paceCacheURL = paceURL
        if let paceURL { paceTracker = QuotaPaceTracker.load(from: paceURL) }
        let registry: AntigravityProfileRegistry?
        do { registry = try self.antigravityStore?.loadRegistry() }
        catch {
            registry = nil
            agyFeedbackMessage = error.localizedDescription
        }
        let summaries = registry?.summaries ?? []
        let activeProfile = registry?.activeProfile
        let provider: GoogleAntigravityQuotaProvider
        if let antigravityProvider {
            provider = antigravityProvider
        } else {
            let accountID = AntigravityQuotaSnapshot.currentAccountID
            // Older versions verified ownership before saving the active profile's reading.
            // Reuse that link only while the login item has remained unchanged.
            let savedQuota = activeProfile?.lastQuotaSnapshot
            let legacyLoginRevision: String? = if registry?.activeLoginRevision == nil,
                                                 let savedQuota, savedQuota.profileID == activeProfile?.id,
                                                 let bridge = self.antigravityStore?.keychain as? SecurityCLIKeychainBridge {
                bridge.quotaLoginRevision(unchangedSince: savedQuota.fetchedAt)
            } else { nil }
            let cacheURL = rootURL.map { antigravityQuotaCacheURL(root: $0, accountID: accountID) }
            if let cacheURL,
               summaries.count > 1,
               activeProfile?.lastQuotaSnapshot == nil,
               let diskData = try? Data(contentsOf: cacheURL),
               let diskSnapshot = try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: diskData),
               diskSnapshot.profileID == nil,
               summaries.contains(where: { !$0.isCurrent && $0.lastQuotaSnapshot?.hasEquivalentReading(to: diskSnapshot) == true }) {
                try? FileManager.default.removeItem(at: cacheURL)
            }
            let requestGuardKeychain = self.antigravityStore?.keychain ?? SecurityCLIKeychainBridge()
            provider = GoogleAntigravityQuotaProvider(
                cacheURL: cacheURL,
                accountID: accountID,
                profileID: activeProfile?.id,
                savedQuota: savedQuota,
                profileCacheDirectory: self.antigravityStore?.quotaCacheDirectory,
                loginRevision: self.antigravityStore.map { store in { @Sendable in store.keychain.quotaLoginRevision() } },
                verifiedLoginRevision: registry?.activeLoginRevision ?? legacyLoginRevision,
                trackCLIIdentity: self.antigravityStore != nil,
                requestGuard: rootURL.map {
                    AntigravityRequestGuard.activeSession(root: $0, keychain: requestGuardKeychain)
                }
            )
        }
        self.antigravityProvider = provider
        self.antigravityProfiles = summaries
        antigravityState = provider.initialState
        hasWidgetAntigravityData = provider.initialState.snapshot != nil
        self.preferences = preferences
        self.panelModel = PopoverViewModel(projectRoot: rootURL, preferences: preferences)
        self.notificationManager = NotificationManager(preferences: preferences)
        self.lastSubscription = PopoverSubscription(stored: preferences.dictionary(forKey: PopoverSubscription.preferenceKey))
        self.apiHealthMonitor = apiHealthMonitor
        let healthHistoryURL = projectRoot.map { URL(fileURLWithPath: $0).appendingPathComponent(".local/state/emerald-health.sqlite3") }
        self.emeraldHealthMonitor = emeraldHealthMonitor ?? EmeraldHealthMonitor(preferences: preferences,
            history: EmeraldHistory(url: healthHistoryURL))
        super.init()
        panelModel.palette = preferences.string(forKey: Self.panelPaletteKey).flatMap(PopoverPalette.init) ?? .ocean
        panelModel.onAction = { [weak self] action in self?.performPanelAction(action) }
        panelModel.resetDetails = { [weak self] selection in
            guard let self, let account = selection.account(in: self.snapshot) else { return nil }
            return self.bankedResetDetails(for: account)
        }
        apiHealthMonitor.onChange = { [weak self] in
            guard let self else { return }
            if let connection = self.monitoredConnection,
               self.emeraldHealthMonitor.isStarted,
               self.emeraldHealthMonitor.enabled {
                self.emeraldHealthMonitor.observePassive(self.apiHealthMonitor.snapshot(for: connection.name))
            }
            self.updateAPIHealthUI()
        }
        self.emeraldHealthMonitor.onChange = { [weak self] in self?.updateAPIHealthUI() }
        providerStatusMonitor.onChange = { [weak self] in self?.publishPopover() }
    }

    static let monitoredRouteKey = "monitored_route_id"

    var monitoredConnection: APIConnection? {
        guard let id = preferences.string(forKey: Self.monitoredRouteKey), !id.isEmpty else { return nil }
        return snapshot.apiConnections?.first { $0.name == id }
    }

    func selectMonitoredRoute(_ id: String) {
        guard id.isEmpty || snapshot.apiConnections?.contains(where: { $0.name == id }) == true else { return }
        preferences.set(id, forKey: Self.monitoredRouteKey)
        withBatchedPublish {
            updateHealthConnections()
            updateAPIHealthUI()
        }
    }

    private func updateHealthConnections() {
        if let connections = snapshot.apiConnections {
            if let stored = preferences.object(forKey: Self.monitoredRouteKey) {
                if let id = stored as? String, !id.isEmpty, !connections.contains(where: { $0.name == id }) {
                    preferences.set("", forKey: Self.monitoredRouteKey)
                }
            } else {
                let legacy = connections.filter { connection in
                    let label = connection.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return label == "emerald" || label == "emerald api"
                }
                preferences.set(legacy.count == 1 ? legacy[0].name : "", forKey: Self.monitoredRouteKey)
            }
        }
        let connection = monitoredConnection
        if connection?.name != emeraldHealthMonitor.routeName { notificationManager.resetAPIOutageObservation() }
        if let connection {
            statisticsWindow?.title = "\(connection.title) · 断连统计"
        } else {
            statisticsWindow?.close()
            statisticsDayTimer?.invalidate()
            statisticsDayTimer = nil
        }
        emeraldHealthMonitor.updateTarget(connection.map {
            EmeraldHealthMonitor.Target(name: $0.name, revision: $0.healthRevision)
        })
        apiHealthMonitor.updateConnections(Set((snapshot.apiConnections ?? []).map(\.name)))
    }

    private static let codexWindowSpecs = PopoverQuotaPeriod.allCases.map {
        (minutes: $0.rawValue, key: $0.paceKey, title: $0.title)
    }
    private static let agyWindowSpecs: [(key: String, title: String)] = [("5h", "5h"), ("weekly", "每周")]

    private func forEachAntigravityBucket(in snapshot: AntigravityQuotaSnapshot,
                                          _ body: (AntigravityPool, String, String, AntigravityQuotaBucket, Double) -> Void) {
        for pool in AntigravityPool.allCases {
            guard let group = pool.group(in: snapshot) else { continue }
            for (window, title) in Self.agyWindowSpecs {
                guard let bucket = group.primaryBucket(window), let remaining = bucket.remainingPercent else { continue }
                body(pool, window, title, bucket, remaining)
            }
        }
    }

    func observeCodexPace(_ snapshot: Snapshot) {
        var changed = false
        for card in snapshot.cards {
            guard let quota = card.quota, quota.error.isEmpty, let updatedAt = quota.updatedAt else { continue }
            for spec in Self.codexWindowSpecs {
                guard let window = quota.windows.first(where: { $0.minutes == spec.minutes }) else { continue }
                if paceTracker.record(service: "codex", accountID: card.name, window: spec.key,
                                      remainingPercent: window.remainingPercent, observedAt: updatedAt,
                                      resetsAt: window.resetsAt, estimated: false) { changed = true }
            }
        }
        if changed, let paceCacheURL { paceTracker.save(to: paceCacheURL) }
    }

    func antigravityPaceAccountID(for snapshot: AntigravityQuotaSnapshot) -> String {
        snapshot.quotaAccountID(fallbackProfileID: antigravityProfiles.first(where: \.isCurrent)?.id)
    }

    func observeAntigravityPace(_ snapshot: AntigravityQuotaSnapshot?) {
        guard let snapshot else { return }
        let accountID = antigravityPaceAccountID(for: snapshot)
        guard !accountID.isEmpty else { return }
        var changed = false
        let observedAt = snapshot.fetchedAt.timeIntervalSince1970
        forEachAntigravityBucket(in: snapshot) { pool, window, _, bucket, remaining in
            if paceTracker.record(service: "antigravity", accountID: accountID, window: "\(pool.wakeKey):\(window)",
                                  remainingPercent: remaining, observedAt: observedAt,
                                  resetsAt: bucket.resetTime?.timeIntervalSince1970, estimated: false) { changed = true }
        }
        if changed, let paceCacheURL { paceTracker.save(to: paceCacheURL) }
    }

    func currentPaceForecasts(now: Date = Date()) -> [String: QuotaPaceForecast] {
        var result: [String: QuotaPaceForecast] = [:]
        for card in snapshot.cards {
            guard let quota = card.quota, quota.error.isEmpty else { continue }
            for spec in Self.codexWindowSpecs {
                guard let window = quota.windows.first(where: { $0.minutes == spec.minutes }),
                      !window.estimatedReset(updatedAt: quota.updatedAt, now: now),
                      let forecast = paceTracker.forecast(service: "codex", accountID: card.name, window: spec.key,
                                                          currentPercent: window.remainingPercent,
                                                          resetsAt: window.resetsAt, now: now) else { continue }
                result[QuotaPaceTracker.seriesKey(service: "codex", accountID: card.name, window: spec.key)] = forecast
            }
        }
        if let snap = antigravityState?.snapshot {
            let accountID = antigravityPaceAccountID(for: snap)
            forEachAntigravityBucket(in: snap) { pool, window, _, bucket, remaining in
                guard !bucket.estimatedReset(fetchedAt: snap.fetchedAt, now: now) else { return }
                let keyName = "\(pool.wakeKey):\(window)"
                if let forecast = paceTracker.forecast(service: "antigravity", accountID: accountID, window: keyName,
                                                       currentPercent: remaining,
                                                       resetsAt: bucket.resetTime?.timeIntervalSince1970, now: now) {
                    result[QuotaPaceTracker.seriesKey(service: "antigravity", accountID: accountID, window: keyName)] = forecast
                }
            }
        }
        return result
    }

    func installEditMenu() {
        // The accessory app still needs menu key equivalents for AppKit's text editors.
        let mainMenu = NSMenu()
        let application = NSMenuItem()
        application.submenu = NSMenu(title: AppBrand.name)
        mainMenu.addItem(application)

        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = mainMenu.addItem(withTitle: edit.title, action: nil, keyEquivalent: "")
        editItem.submenu = edit
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let instances = Bundle.main.bundleIdentifier.map(NSRunningApplication.runningApplications(withBundleIdentifier:)) ?? []
        if instances.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            NSApplication.shared.terminate(nil)
            return
        }
        installEditMenu()
        root = Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String ?? ""
        python = Bundle.main.object(forInfoDictionaryKey: "PythonPath") as? String ?? "/usr/bin/python3"
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        NotificationCenter.default.addObserver(self, selector: #selector(updatePanelEnvironment),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updatePanelEnvironment),
            name: NSColor.systemColorsDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updatePanelEnvironment),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidSleep),
            name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenDidLock),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenDidUnlock),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        startBackgroundServices()
        desktopCard.show()
        if let tab = pendingDesktopTab {
            pendingDesktopTab = nil
            openDesktopTab(tab)
        } else if CommandLine.arguments.contains("--show-settings") {
            show()
        }
    }

    private func startBackgroundServices() {
        loginBridge.start(root: root, python: python)
        emeraldHealthMonitor.start { [weak self] name, completion in
            guard let self else { completion(.init(outcome: .requestError, httpStatus: nil)); return }
            self.backend("emerald-check", arguments: ["--account", name]) { code, output in
                let result = code == 0 ? try? JSONDecoder().decode(EmeraldHealthMonitor.Result.self, from: Data(output.utf8)) : nil
                completion(result ?? .init(outcome: .requestError, httpStatus: nil))
            }
        }
        updateHealthConnections()
        apiHealthMonitor.start { [weak self] completion in
            guard let self else { completion(nil); return }
            self.backend("api-response-health", arguments: ["--cached-cursor"]) { code, output in
                guard code == 0,
                      let result = try? JSONDecoder().decode([String: APIResponseObservation].self, from: Data(output.utf8))
                else { completion(nil); return }
                completion(result)
            }
        }
        providerStatusMonitor.start()
        render()
        pollQuotas()
        loginBridgeTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.loginBridge.start(root: self.root, python: self.python)
        }
        scheduleCodexPollTimer()
        pollAntigravityQuota()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let tab = urls.compactMap(DesktopCardTab.init(url:)).last else { return }
        if item == nil {
            pendingDesktopTab = tab
        } else {
            openDesktopTab(tab)
        }
    }

    private func openDesktopTab(_ tab: DesktopCardTab) {
        switch tab {
        case .overview: panelModel.select(.overview)
        case .codex: panelModel.select(.codex)
        case .antigravity: panelModel.select(.antigravity)
        }
        show()
    }

    func scheduleCodexPollTimer() {
        codexPollTimer?.invalidate()
        codexPollTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(codexPollSeconds), repeats: true) { [weak self] _ in
            self?.pollQuotas()
        }
    }

    private func pollQuotas() {
        guard !systemAsleep, !refreshingQuota else { return }
        refreshQuota(currentOnly: !popover.isShown)
    }

    func pollAntigravityQuota() {
        guard !isAntigravityAutoPollSuspended else { return }
        cancelAntigravityResumeCheck()
        invalidateAntigravityPollTimer()
        refreshAntigravityQuota()
    }

    func invalidateAntigravityPollTimer() {
        antigravityPollScheduleGeneration &+= 1
        antigravityPollScheduleTask?.cancel()
        antigravityPollScheduleTask = nil
        antigravityPollTimer?.invalidate()
        antigravityPollTimer = nil
        nextScheduledAntigravityPollDate = nil
        nextScheduledAntigravityPollInterval = nil
    }

    func scheduleAntigravityPollTimer() {
        invalidateAntigravityPollTimer()
        guard !antigravityManualRefreshOnly, !isAntigravityAutoPollSuspended,
              !agyActionBusy, antigravityRefreshTask == nil else { return }
        let generation = antigravityPollScheduleGeneration
        antigravityPollScheduleTask = Task { @MainActor [weak self, antigravityProvider] in
            guard let self else { return }
            let due = await antigravityProvider.nextAutomaticPollDate(interval: self.configuredAntigravityPollInterval)
            let currentNow = await antigravityProvider.currentTime()
            guard generation == self.antigravityPollScheduleGeneration,
                  !Task.isCancelled,
                  !self.antigravityManualRefreshOnly,
                  !self.isAntigravityAutoPollSuspended,
                  !self.agyActionBusy,
                  self.antigravityRefreshTask == nil else { return }
            self.antigravityPollScheduleTask = nil
            guard let due else { return }
            let interval = max(0.05, due.timeIntervalSince(currentNow))
            self.nextScheduledAntigravityPollDate = due
            self.nextScheduledAntigravityPollInterval = interval
            let timer = Timer(timeInterval: interval, target: self, selector: #selector(self.handleAntigravityPollTimer),
                              userInfo: nil, repeats: false)
            self.antigravityPollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    @objc private func handleAntigravityPollTimer() {
        antigravityPollTimer = nil
        nextScheduledAntigravityPollDate = nil
        nextScheduledAntigravityPollInterval = nil
        pollAntigravityQuota()
    }

    private func refreshDesktopCardAccounts() {
        guard !systemAsleep else { return }
        let page = desktopCard.visiblePage
        if !page.codex.isEmpty { refreshQuota(currentOnly: true) }
    }

    func dismissPanel() { panelHost.close() }

    @objc func toggle(_ button: NSStatusBarButton) {
        if NSApplication.shared.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let settings = menu.addItem(withTitle: "设置…", action: #selector(openSettingsMenu), keyEquivalent: ",")
            settings.target = self
            menu.addItem(withTitle: "桌面卡片", action: nil, keyEquivalent: "").submenu = desktopCard.settingsMenu()
            menu.addItem(.separator())
            menu.addItem(withTitle: "关于 \(AppBrand.name)", action: #selector(showAbout), keyEquivalent: "").target = self
            let quit = menu.addItem(withTitle: "退出 \(AppBrand.name)", action: #selector(quit), keyEquivalent: "q")
            quit.target = self
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
        } else if popover.isShown {
            dismissPanel()
        } else {
            show()
        }
    }

    @objc private func updatePanelEnvironment() {
        item?.button?.image = statusItemIcon.makeImage()
        desktopCard.screenConfigurationChanged()
        guard popover.isShown else { return }
        popover.appearance = panelAppearance.nativeAppearance
        panelHost.synchronizeSize()
    }

    func show() {
        guard let button = item?.button else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        publishPopover()
        popover.appearance = panelAppearance.nativeAppearance
        panelHost.show(anchoredTo: button)
        refreshQuota()
        if selectedService == .antigravity { refreshAntigravityQuota(cachedOnly: true) }
    }

    func applicationDidResignActive(_ notification: Notification) {
        dismissPanel()
    }

    func applicationWillTerminate(_ notification: Notification) {
        desktopCard.close()
        panelHost.close()
        switchSuccessTimer?.invalidate()
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        cancelAntigravityResumeCheck()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        resetTimer?.invalidate()
        loginBridgeTimer?.invalidate()
        codexPollTimer?.invalidate()
        invalidateAntigravityPollTimer()
        antigravityRefreshTask?.cancel()
        agyEnrollTask?.cancel()
        apiHealthMonitor.stop()
        statisticsDayTimer?.invalidate()
        emeraldHealthMonitor.stop()
        providerStatusMonitor.stop()
        backendDaemon.stop()
        loginBridge.stop()
        let runningHelpers = backendLock.withLock {
            let values = Array(activeBackends.values)
            activeBackends.removeAll()
            return values
        }
        for helper in runningHelpers where helper.isRunning {
            helper.terminate()
        }
    }

    private func configureStatusItem() {
        guard let button = item?.button else { return }
        item.length = NSStatusItem.squareLength
        button.title = ""
        button.image = statusItemIcon.makeImage()
        button.imagePosition = .imageOnly
        button.toolTip = AppBrand.name
        button.setAccessibilityLabel(AppBrand.name)
        button.target = self
        button.action = #selector(toggle(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    private var accountDisplayMessage: String {
        if snapshot.currentIsAPI == true, let connection = snapshot.apiConnections?.first(where: { $0.name == snapshot.currentName }) {
            return "已选择 " + connection.title
        }
        return snapshot.currentMessage
    }

    func render() {
        scheduleResetDisplay()
        publishPopover()
    }

    func syncUI(render shouldRender: Bool = false) {
        if shouldRender { render() } else { publishPopover() }
    }

    func publishPopover() {
        if publishBatchDepth > 0 {
            publishDeferred = true
            return
        }
        var data = PopoverData()
        data.snapshot = snapshot
        data.subscription = PopoverSubscription.displayed(in: snapshot, last: lastSubscription)
        data.refreshingCodex = refreshingQuota
        data.canRefreshCodex = !refreshingQuota && switchingAccount == nil && !waking && !handlingBankedReset
        data.codexError = quotaRefreshError
        data.switchingConnection = switchingAccount
        data.canSwitchCodex = !authorizing && switchingAccount == nil
        data.canRenameCodex = data.canSwitchCodex && renamingAccount == nil
        if switchingAccount != nil {
            data.connectionFeedback = "正在切换…"
        } else if connectionSwitchError != nil {
            data.connectionFeedback = "切换失败"
        } else if switchSuccessTimer != nil {
            let title = data.currentAPI?.title ?? data.subscription.map(data.codexTitle) ?? accountDisplayMessage
            data.connectionFeedback = "已切换到 \(title)"
        }
        if snapshot.currentIsAPI == true || lastSwitchNeedsReopenHint {
            data.connectionHint = "现有 Codex 会话可能需要重新打开，才能使用新配置。"
        }
        let connections = snapshot.apiConnections ?? []
        data.apiHealth = Dictionary(connections.map { ($0.name, apiHealthPresentation(for: $0)) },
                                    uniquingKeysWith: { first, _ in first })
        if let connection = monitoredConnection {
            data.emerald = PopoverEmeraldStatus(connection: connection, health: apiHealthPresentation(for: connection),
                                               week: emeraldWeek, automatic: emeraldHealthMonitor.enabled)
        }
        data.antigravityState = antigravityState
        data.antigravityProfiles = antigravityProfiles
        data.switchingAntigravityID = switchingAntigravityID
        data.canSwitchAntigravity = !agyActionBusy && switchingAntigravityID == nil && antigravityRefreshTask == nil
        data.canRenameAntigravity = data.canSwitchAntigravity
        let hasActiveAgySession = antigravityState?.status != .authenticationRequired
            && antigravityState?.status != .cliUnavailable
            && antigravityState?.snapshot != nil
        data.canEnrollAntigravity = antigravityStore != nil
            && hasActiveAgySession
            && (antigravityState?.usableSnapshot?.isUnlinked == true
                || !antigravityProfiles.contains(where: \.isCurrent) && antigravityProfiles.count < AntigravityAccountStore.maxProfiles)
            && !agyActionBusy
        data.antigravityAvailable = true
        data.refreshingAntigravity = antigravityReading || antigravityState?.status == .loading
        data.antigravityActionStatus = agyActionStatus ?? agyFeedbackMessage
        data.savingSchedule = updatingSchedule
        data.updatingCodexWake = updatingAccountName
        data.updatingCodexWakeModel = updatingCodexWakeModel
        data.updatingAntigravityWake = updatingAgyWakeKey
        data.refreshingAntigravityWakeModels = refreshingAgyWakeModels
        data.codexWakeFeedback = accountFeedback
        data.antigravityWakeFeedback = agyWakeFeedback
        data.readingDetails = readingDetails
        data.waking = waking
        data.desktopCardHidden = desktopCard.isHidden
        data.paceForecasts = currentPaceForecasts()
        data.codexRecommendation = computeCodexRecommendation(for: data)
        data.providerStatuses = providerStatusMonitor.statuses
        panelModel.data = data
        // The view model applies the user's account order on assignment.
        data = panelModel.data
        syncAccountManagerModel()
        let now = Date()
        let card = LimitArcWidgetSnapshot(popover: data, now: now)
        updateStatusItemIcon(now: now)
        desktopCard.update(card, orbCandidates: data.orbCandidates(for: card, now: now),
                           antigravityEmail: data.antigravityEmail(for: data.desktopAntigravityProfile))
        if hasWidgetCodexData || hasWidgetAntigravityData, let store = widgetSnapshotStore {
            do {
                try store.publish(card, codexLoaded: hasWidgetCodexData,
                                  antigravityLoaded: hasWidgetAntigravityData) {
                    WidgetCenter.shared.reloadAllTimelines()
                }
            } catch {
                NSLog("LimitArc widget snapshot write failed: %@", error.localizedDescription)
            }
        }

        if case .resetCards(let account) = panelModel.selection.page,
           account.account(in: snapshot)?.bankedReset == nil {
            panelModel.open(.main)
        }
    }

    private func updateStatusItemIcon(now: Date = Date()) {
        let lowest = panelModel.data.statusItemLowestQuota(for: panelModel.selection.tile,
                                                          antigravityPool: desktopCard.antigravityPool, now: now)
        let nextIcon = StatusItemIcon(lowestQuota: lowest)
        guard nextIcon != statusItemIcon else { return }
        statusItemIcon = nextIcon
        item?.button?.image = nextIcon.makeImage()
    }

    private func performPanelAction(_ action: PopoverAction) {
        switch action {
        case .selectTile(let tile):
            updateStatusItemIcon()
            if tile == .antigravity { refreshAntigravityQuota(cachedOnly: true) }
        case .refresh:
            manualRefreshQuota()
        case .quit:
            quit()
        case .openSettings(let section):
            openSettings(section: section)
        case .statistics:
            showEmeraldStatistics()
        case .usageStats:
            showLocalUsageStats()
        case .toggleDesktopCardHidden:
            toggleDesktopCardHidden()
        case .about:
            showAbout()
        case .manageAccounts:
            openAccountManager()
        case .selectConnection(let name):
            switchAccount(name)
        case .renameCodex(let name):
            renameChatGPTAccount(name)
        case .selectAntigravityAccount(let id):
            switchAntigravityAccount(id)
        case .renameAntigravity(let id):
            renameAntigravityAccount(id)
        case .enrollCurrentAntigravity:
            enrollCurrentAntigravity()
        case .recoverAntigravity:
            recoverAntigravityQuota()
        case .refreshAPIHistory:
            apiHealthMonitor.poll(force: true)
        case .editSchedule:
            editSchedule()
        case .wakeRecords(let service):
            readExecutionDetails(time: nil, records: true, service: service)
        case .wakePeriod(let service, let time):
            readExecutionDetails(time: time, service: service)
        case .toggleCodexWake(let name, let enabled):
            toggleChatGPTAccountWake(name, enabled: enabled)
        case .setCodexWakeModel(let model, let effort):
            updateCodexWakeModel(model: model, effort: effort)
        case .toggleAntigravityWake(let enabled):
            toggleAntigravityAccountWake(enabled: enabled)
        case .togglePoolWake(let pool, let enabled):
            toggleAntigravityPoolWake(pool: pool.wakeKey, enabled: enabled)
        case .setAntigravityWakeModel(let pool, let model):
            setAntigravityWakeModel(pool: pool.wakeKey, model: model)
        case .refreshAntigravityWakeModels:
            refreshAntigravityWakeModels()
        case .dismissSwitchRecommendation(let key):
            dismissedSwitchRecommendations.insert(key)
            publishPopover()
        }
    }

    private func computeCodexRecommendation(for data: PopoverData, now: Date = Date()) -> SmartSwitchRecommendation? {
        guard !refreshingQuota, quotaRefreshError == nil, snapshot.currentIsAPI != true,
              let currentID = snapshot.currentName else { return nil }
        let candidates: [SmartSwitchCandidate] = snapshot.deduplicatedCards.compactMap { card in
            guard let quota = card.quota, !quota.stale, let updatedAt = quota.updatedAt,
                  !quota.windows.contains(where: { $0.estimatedReset(updatedAt: updatedAt, now: now) }),
                  !quota.windows.contains(where: { $0.minutes == 43_200 && $0.remainingPercent <= 0 }) else { return nil }
            let five = quota.windows.first(where: { $0.minutes == 300 })
            let week = quota.windows.first(where: { $0.minutes == 10080 })
            return SmartSwitchCandidate(
                id: card.name,
                title: data.codexTitle(card),
                fiveHourPercent: five?.remainingPercent,
                weeklyPercent: week?.remainingPercent,
                hasError: !quota.error.isEmpty,
                updatedAt: updatedAt,
                resetsAt: five?.resetsAt
            )
        }
        return SmartSwitchAdvisor.recommend(
            service: "codex",
            currentID: currentID,
            candidates: candidates,
            dismissedKeys: dismissedSwitchRecommendations
        )
    }

    func manualRefreshQuota(for tile: PopoverTile? = nil) {
        let tile = tile ?? panelModel.selection.tile
        switch tile {
        case .overview, .codex:
            refreshQuota(force: true)
            if tile == .overview { refreshAntigravityQuota(force: true) }
        case .antigravity:
            refreshAntigravityQuota(force: true)
        }
    }

    @objc func toggleDesktopCardHidden() {
        desktopCard.setHidden(!desktopCard.isHidden)
    }

    @objc func openSettingsMenu() {
        openSettings()
    }

    func apiHealthPresentation(for connection: APIConnection) -> APIHealthSnapshot {
        let passive = apiHealthMonitor.snapshot(for: connection.name)
        guard emeraldHealthMonitor.isStarted, monitoredConnection?.name == connection.name else { return passive }
        let monitored = emeraldHealthMonitor.snapshot()
        return APIHealthFusion.combine(active: monitored, passive: passive, now: emeraldHealthMonitor.observationTime)
    }

    private func refreshEmeraldWeek() {
        let zone: TimeZone = preferences.bool(forKey: EmeraldStatisticsModel.localKey) ? .autoupdatingCurrent : EmeraldReport.defaultZone
        let report = emeraldHealthMonitor.routeName.flatMap {
            emeraldHealthMonitor.history.report($0, at: emeraldHealthMonitor.observationTime, weeks: 1, zone: zone)
        }
        emeraldWeek = report?.cells.reduce(into: EmeraldBin()) { $0.merge($1) }
    }

    private func updateAPIHealthUI() {
        if emeraldHealthMonitor.routeName != nil { scheduleStatisticsDayBoundary() }
        refreshEmeraldWeek()
        observeEmeraldNotifications()
        if statisticsWindow?.isVisible == true { statisticsModel?.refresh() }
        publishPopover()
    }

    @objc func systemWillSleep() {
        systemAsleep = true
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        suspendAntigravityAutoPolling()
        emeraldHealthMonitor.willSleep()
    }

    @objc func systemDidWake() {
        systemAsleep = false
        emeraldHealthMonitor.didWake()
        notificationManager.didWake()
        panelModel.now = Date()
        publishPopover()
        scheduleResetDisplay()
        wakeRefreshWorkItem?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, !self.systemAsleep else { return }
            self.wakeRefreshWorkItem = nil
            self.pollQuotas()
        }
        wakeRefreshWorkItem = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
        scheduleAntigravityResumeCheck()
    }

    @objc func screensDidSleep() {
        displayAsleep = true
        suspendAntigravityAutoPolling()
    }

    @objc func screensDidWake() {
        displayAsleep = false
        scheduleAntigravityResumeCheck()
    }

    @objc func screenDidLock() {
        screenLocked = true
        suspendAntigravityAutoPolling()
    }

    @objc func screenDidUnlock() {
        screenLocked = false
        scheduleAntigravityResumeCheck()
    }

    private func suspendAntigravityAutoPolling() {
        cancelAntigravityResumeCheck()
        invalidateAntigravityPollTimer()
        if agyRefreshingAutomatically {
            invalidateAntigravityRefresh()
            syncUI()
        }
    }

    private func cancelAntigravityResumeCheck() {
        antigravityResumeWorkItem?.cancel()
        antigravityResumeWorkItem = nil
    }

    private func scheduleAntigravityResumeCheck() {
        cancelAntigravityResumeCheck()
        guard !isAntigravityAutoPollSuspended, !antigravityManualRefreshOnly else { return }
        let delay = max(0, antigravityResumeDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.antigravityResumeWorkItem = nil
            self.pollAntigravityQuota()
        }
        antigravityResumeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc func checkEmeraldNow() {
        guard monitoredConnection != nil else { return }
        emeraldHealthMonitor.checkNow()
    }

    // A visible report must roll over even when automatic probes are disabled.
    private func scheduleStatisticsDayBoundary() {
        let zone: TimeZone = preferences.bool(forKey: EmeraldStatisticsModel.localKey) ? .current : EmeraldReport.defaultZone
        let calendar = EmeraldReport.calendar(zone)
        let boundary = calendar.dateInterval(of: .day, for: Date())!.end
        if statisticsDayTimer?.fireDate == boundary { return }
        statisticsDayTimer?.invalidate()
        let timer = Timer(fire: boundary, interval: 0, repeats: false) { [weak self] _ in
            self?.statisticsDayTimer = nil
            self?.updateAPIHealthUI()
        }
        statisticsDayTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func showEmeraldStatistics() {
        guard let connection = monitoredConnection else { return }
        dismissPanel()
        if statisticsWindow == nil {
            let model = EmeraldStatisticsModel(monitor: emeraldHealthMonitor, preferences: preferences) { [weak self] in self?.updateAPIHealthUI() }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 340),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: EmeraldStatisticsView(model: model))
            window.contentMinSize = NSSize(width: 660, height: 320)
            window.isReleasedWhenClosed = false
            window.center()
            statisticsModel = model
            statisticsWindow = window
        }
        statisticsWindow?.title = "\(connection.title) · 断连统计"
        statisticsModel?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        statisticsWindow?.makeKeyAndOrderFront(nil)
    }

    func scheduleResetDisplay() {
        resetTimer?.invalidate()
        let now = Date().timeIntervalSince1970
        let resets = snapshot.cards.flatMap { card -> [Double] in
            guard let quota = card.quota, let updated = quota.updatedAt else { return [] }
            return quota.windows.compactMap { window in
                guard let reset = window.resetsAt, reset > now, updated < reset else { return nil }
                return reset
            }
        }
        let poolResets: [Double] = antigravityState?.snapshot.map { snap -> [Double] in
            let fetched = snap.fetchedAt.timeIntervalSince1970
            return snap.groups.flatMap(\.buckets).compactMap { bucket -> Double? in
                guard let reset = bucket.resetTime?.timeIntervalSince1970,
                      fetched < reset, reset > now else { return nil }
                return reset
            }
        } ?? []
        guard let next = (resets + poolResets).min() else { return }
        resetTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, next - now), repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.withBatchedPublish {
                self.render()
                if poolResets.contains(next) {
                    self.refreshAntigravityQuota(cachedOnly: true)
                }
                if resets.contains(next) { self.refreshQuota(currentOnly: !self.popover.isShown) }
            }
        }
    }

    func refreshQuota(force: Bool = false, currentOnly: Bool = false) {
        readCodexSnapshot(.init(scope: currentOnly ? .current : .all, force: force))
    }

    func refresh() {
        readCodexSnapshot(.init(scope: .status))
    }

    private func readCodexSnapshot(_ request: CodexRead) {
        guard switchingAccount == nil else { return }
        let read = waking || handlingBankedReset ? CodexRead(scope: .status) : request
        if refreshing || refreshingQuota {
            if pendingCodexRead == nil { pendingCodexRead = read }
            else { pendingCodexRead?.include(read) }
            return
        }
        let generation = identityGeneration
        refreshing = read.scope == .status
        refreshingQuota = read.scope != .status
        if refreshingQuota { render() }
        let action: String
        var arguments = read.force ? ["--force"] : []
        switch read.scope {
        case .status:
            action = "status"
        case .current:
            action = "quota-current"
            arguments += desktopCard.visiblePage.codex.map { "--visible-account=\($0.id)" }
        case .all:
            action = "quota-refresh"
        }
        backend(action, arguments: arguments) { code, output in
            self.refreshing = false
            self.refreshingQuota = false
            var next = self.pendingCodexRead
            self.pendingCodexRead = nil
            if generation != self.identityGeneration {
                next = next ?? CodexRead(scope: read.scope == .status ? .status : .current)
            } else {
                self.withBatchedPublish {
                    if code == 0, let value = try? JSONDecoder().decode(Snapshot.self, from: Data(output.utf8)) {
                        self.snapshot = value
                        if read.scope != .status { self.quotaRefreshError = nil }
                    } else if read.scope != .status {
                        self.message = "额度暂时无法更新，请稍后重试。"
                        self.quotaRefreshError = self.message
                        next = next ?? CodexRead(scope: .status)
                    } else if !self.authorizing {
                        self.message = "暂时无法读取账户，请重新打开卡片重试。"
                    }
                    self.render()
                }
            }
            if let next, !self.systemAsleep { self.readCodexSnapshot(next) }
        }
    }

    func backend(_ action: String, arguments: [String] = [], input: Data? = nil,
                 timeout: TimeInterval? = nil, completion: @escaping (Int32, String) -> Void) {
        let limit = timeout ?? (
            action == "add" ? 630 :
            ["wake-execute", "wake-now", "agy-wake-execute"].contains(action) ? 400 :
            ["wake-preview", "agy-wake-preview"].contains(action) ? 90 : 60
        )
        if !root.isEmpty, BackendDaemon.canHandle(action: action, input: input) {
            backendDaemon.execute(action, arguments: arguments, root: root, python: python, timeout: limit) { [weak self] code, output, shouldFallback in
                if shouldFallback {
                    self?.runBackendProcess(action, arguments: arguments, input: input, timeout: limit, completion: completion)
                } else {
                    completion(code, output)
                }
            }
            return
        }
        runBackendProcess(action, arguments: arguments, input: input, timeout: limit, completion: completion)
    }

    private func runBackendProcess(_ action: String, arguments: [String] = [], input: Data? = nil,
                                   timeout limit: TimeInterval, completion: @escaping (Int32, String) -> Void) {
        let executable = python
        let script = root + "/src/menu_backend.py"
        DispatchQueue.global().async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-B", script, action] + arguments
            let pipe = Pipe()
            let stdin = input.map { _ in Pipe() }
            process.standardOutput = pipe
            process.standardError = pipe
            if let stdin { process.standardInput = stdin } else { process.standardInput = FileHandle.nullDevice }
            var output = ""
            var code: Int32 = 1
            var timedOut = false
            let processID = ObjectIdentifier(process)
            let watchdog = DispatchWorkItem {
                guard process.isRunning else { return }
                timedOut = true
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
            do {
                try process.run()
                self?.backendLock.withLock { self?.activeBackends[processID] = process }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit, execute: watchdog)
                if let input, let stdin {
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { try? stdin.fileHandleForWriting.close() }
                        try? stdin.fileHandleForWriting.write(contentsOf: input)
                    }
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                self?.backendLock.withLock { _ = self?.activeBackends.removeValue(forKey: processID) }
                if timedOut {
                    output = "后台操作超时，请稍后重试。"
                    code = 124
                } else {
                    output = String(data: data, encoding: .utf8) ?? "操作未完成"
                    code = process.terminationStatus
                }
            } catch {
                watchdog.cancel()
                self?.backendLock.withLock { _ = self?.activeBackends.removeValue(forKey: processID) }
                output = error.localizedDescription
            }
            let result = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = code
            DispatchQueue.main.async { completion(status, result) }
        }
    }

    func setCodexPollSeconds(_ seconds: Int) {
        let setting = QuotaPollInterval.codexSeconds
        guard setting.range.contains(seconds), seconds != codexPollSeconds else { return }
        preferences.set(seconds, forKey: setting.key)
        scheduleCodexPollTimer()
        syncAccountManagerModel()
    }

    func setAntigravityPollMinutes(_ minutes: Int) {
        let setting = QuotaPollInterval.antigravityMinutes
        guard setting.range.contains(minutes), minutes != antigravityPollMinutes else { return }
        preferences.set(minutes, forKey: setting.key)
        scheduleAntigravityPollTimer()
        syncAccountManagerModel()
    }

    func setAntigravityAutoPoll(_ enabled: Bool) {
        let manualOnly = !enabled
        guard manualOnly != antigravityManualRefreshOnly else { return }
        preferences.set(manualOnly, forKey: "antigravityManualRefreshOnly")
        if manualOnly {
            cancelAntigravityResumeCheck()
            invalidateAntigravityPollTimer()
            if agyRefreshingAutomatically {
                invalidateAntigravityRefresh()
            }
        } else {
            refreshAntigravityQuota(cachedOnly: true)
            scheduleAntigravityPollTimer()
        }
        syncAccountManagerModel()
    }

    func setPanelAppearance(_ mode: PopoverAppearanceMode) {
        preferences.set(mode.rawValue, forKey: Self.panelAppearanceKey)
        popover.appearance = mode.nativeAppearance
        syncAccountManagerModel()
    }

    func setPanelPalette(_ palette: PopoverPalette) {
        panelModel.palette = palette
        preferences.set(palette.rawValue, forKey: Self.panelPaletteKey)
        syncAccountManagerModel()
    }

    func updateNotificationSetting(_ keyPath: WritableKeyPath<NotificationPreferences, Bool>, _ enabled: Bool) {
        notificationManager.update { $0[keyPath: keyPath] = enabled }
        syncAccountManagerModel()
    }

    func observeCodexNotifications(_ snapshot: Snapshot) {
        let now = Date()
        if snapshot.currentIsAPI != true,
           let current = snapshot.currentName,
           let card = snapshot.cards.first(where: { $0.name == current }),
           let quota = card.quota, quota.error.isEmpty {
            let label = card.displayName?.isEmpty == false ? card.displayName! : (card.email.components(separatedBy: "@").first ?? card.name)
            let inputs = Self.codexWindowSpecs.compactMap { spec -> QuotaAlertInput? in
                guard let window = quota.windows.first(where: { $0.minutes == spec.minutes }) else { return nil }
                return QuotaAlertInput(service: "Codex", accountKey: card.name, accountLabel: label,
                                       windowKey: spec.key, windowLabel: spec.title, percent: window.remainingPercent,
                                       resetsAt: window.resetsAt, estimated: window.estimatedReset(updatedAt: quota.updatedAt, now: now))
            }
            notificationManager.observeQuotas(inputs, now: now)
        }
        let wakeInputs = (snapshot.today?.periods ?? []).map {
            WakePeriodAlertInput(service: "Codex", periodTime: $0.time, state: $0.state, text: $0.text)
        } + (snapshot.agyWake?.today?.periods ?? []).map {
            WakePeriodAlertInput(service: "Antigravity", periodTime: $0.time, state: $0.state, text: $0.text)
        }
        notificationManager.observeWakePeriods(wakeInputs, now: now)
    }

    func observeAntigravityNotifications(_ snapshot: AntigravityQuotaSnapshot?) {
        guard let snapshot else { return }
        let accountID = antigravityPaceAccountID(for: snapshot)
        let now = Date()
        let label = antigravityProfiles.first { $0.id == accountID }?.effectiveTitle ?? "当前 CLI"
        var inputs: [QuotaAlertInput] = []
        forEachAntigravityBucket(in: snapshot) { pool, window, title, bucket, remaining in
            inputs.append(QuotaAlertInput(service: "Antigravity", accountKey: accountID, accountLabel: label,
                                          windowKey: "\(pool.wakeKey):\(window)", windowLabel: "\(pool.title) \(title)",
                                          percent: remaining, resetsAt: bucket.resetTime?.timeIntervalSince1970,
                                          estimated: bucket.estimatedReset(fetchedAt: snapshot.fetchedAt, now: now)))
        }
        notificationManager.observeQuotas(inputs, now: now)
    }

    private func observeEmeraldNotifications() {
        guard let connection = monitoredConnection, emeraldHealthMonitor.isStarted, emeraldHealthMonitor.enabled else {
            notificationManager.resetAPIOutageObservation()
            return
        }
        let health = emeraldHealthMonitor.snapshot()
        guard health.phase == .verified || health.phase == .failed else { return }
        notificationManager.observeEmerald(isOutage: health.outageStartedAt != nil, routeTitle: connection.title)
    }

    @objc func showAbout() {
        dismissPanel()
        NSApp.activate(ignoringOtherApps: true)
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: AppBrand.name,
            .credits: NSAttributedString(string: AppBrand.productDescription),
        ]
        if let icon = AppBrand.icon { options[.applicationIcon] = icon }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    func setMonitoredRouteAutomaticChecks(_ enabled: Bool) {
        guard monitoredConnection != nil else { return }
        emeraldHealthMonitor.setEnabled(enabled)
    }

    func setLoginEnabled(_ enabled: Bool) {
        guard !updatingLogin else { return }
        updatingLogin = true
        syncAccountManagerModel()
        backend(enabled ? "login-on" : "login-off") { code, output in
            self.withBatchedPublish {
                self.updatingLogin = false
                if code == 0 { self.snapshot.launchAtLogin = enabled }
                self.message = code == 0 ? "" : output
                self.render()
            }
            self.syncAccountManagerModel()
            self.refresh()
            if code != 0 {
                self.reportOperationIssue("登录时启动设置未保存", details: output.isEmpty ? "无法更新登录启动项，请重试。" : output)
            }
        }
    }

    @objc func quit() { NSApplication.shared.terminate(nil) }
}

let app = NSApplication.shared
let delegate = MenuApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
