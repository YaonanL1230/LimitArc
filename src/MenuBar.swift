import AppKit
import SwiftUI
import WidgetKit

final class MenuApp: NSObject, NSApplicationDelegate {
    var item: NSStatusItem! {
        didSet { configureStatusItem() }
    }
    private var statusItemIcon = StatusItemIcon.normal
    let panelModel = PopoverViewModel()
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
    private var panelAppearance: PopoverAppearanceMode {
        preferences.string(forKey: Self.panelAppearanceKey).flatMap(PopoverAppearanceMode.init) ?? .system
    }
    private var pollTimer: Timer?
    private var antigravityPollTimer: Timer?
    static let antigravityPollInterval: TimeInterval = 15 * 60
    let antigravityProvider: GoogleAntigravityQuotaProvider
    var agyActionStatus: String?
    var agyFeedbackMessage: String?
    var updatingAgyWakeKey: String?
    var agyWakeFeedback: String?
    var agyActionBusy: Bool { agyActionStatus != nil }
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
    private(set) var emeraldHealthMonitor: EmeraldHealthMonitor
    private let healthHistoryURL: URL?
    private var waitingForInteraction = CommandLine.arguments.contains("--wait-for-interaction")
    private var emeraldWeek: EmeraldBin?
    var root = ""
    var python = ""
    var refreshing = false
    var refreshingQuota = false
    private var codexVisibleRefreshPending = false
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
    private var wakeRefreshWorkItem: DispatchWorkItem?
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
    private lazy var desktopCard = DesktopCardController(
        preferences: preferences,
        refresh: { [weak self] in
            self?.resumeAfterMigration()
            self?.manualRefreshQuota(for: .overview)
        },
        switchAccount: { [weak self] tab, id in
            if tab == .codex { self?.switchAccount(id) }
        },
        openAccountManager: { [weak self] in self?.openAccountManager() },
        onOrbClick: { [weak self] in self?.resumeAfterMigration() },
        visibleAccountsChanged: { [weak self] in
            DispatchQueue.main.async { [weak self] in self?.refreshDesktopCardAccounts() }
        },
        onAntigravityPoolChanged: { [weak self] in self?.updateStatusItemIcon() },
        open: { [weak self] tab in self?.openDesktopTab(tab) }
    )

    var snapshot = Snapshot() {
        didSet {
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
            syncAccountManagerModel()
            publishPopover()
        }
    }

    init(antigravityProvider: GoogleAntigravityQuotaProvider? = nil,
         antigravityStore: AntigravityAccountStore? = nil,
         preferences: UserDefaults = .standard,
         apiHealthMonitor: APIHealthMonitor = APIHealthMonitor(),
         emeraldHealthMonitor: EmeraldHealthMonitor? = nil,
         menuVisibleFrame: @escaping (NSStatusBarButton?) -> NSRect? = {
             $0?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
         }) {
        self.menuVisibleFrame = menuVisibleFrame
        let projectRoot = Bundle.main.object(forInfoDictionaryKey: "ProjectRoot") as? String
        let rootURL = projectRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let isUITesting = Bundle.main.object(forInfoDictionaryKey: "LimitArcUITesting") as? Bool == true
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
        let summaries = self.antigravityStore?.summaries() ?? []
        let activeProfile = self.antigravityStore?.activeProfile()
        let guardKey = activeProfile?.id ?? AntigravityQuotaSnapshot.currentAccountID
        let provider: GoogleAntigravityQuotaProvider
        if let antigravityProvider {
            provider = antigravityProvider
        } else {
            let accountID = AntigravityQuotaSnapshot.currentAccountID
            let cacheURL = rootURL?.appendingPathComponent(".local/antigravity-quota")
                .appendingPathComponent(antigravityHexFilename(for: accountID))
            if let cacheURL,
               summaries.count > 1,
               activeProfile?.lastQuotaSnapshot == nil,
               let diskData = try? Data(contentsOf: cacheURL),
               let diskSnapshot = try? JSONDecoder().decode(AntigravityQuotaSnapshot.self, from: diskData),
               diskSnapshot.profileID == nil,
               summaries.contains(where: { !$0.isCurrent && $0.lastQuotaSnapshot?.hasEquivalentReading(to: diskSnapshot) == true }) {
                try? FileManager.default.removeItem(at: cacheURL)
            }
            let requestGuard = rootURL.map {
                AntigravityRequestGuard(
                    directory: $0.appendingPathComponent(AntigravityRequestGuard.relativeDirectory, isDirectory: true),
                    accountID: guardKey
                )
            }
            provider = GoogleAntigravityQuotaProvider(
                cacheURL: cacheURL,
                accountID: accountID,
                profileID: activeProfile?.id,
                requestGuard: requestGuard
            )
        }
        self.antigravityProvider = provider
        self.antigravityProfiles = summaries
        antigravityState = provider.initialState
        hasWidgetAntigravityData = provider.initialState.snapshot != nil
        self.preferences = preferences
        self.notificationManager = NotificationManager(preferences: preferences)
        self.lastSubscription = PopoverSubscription(stored: preferences.dictionary(forKey: PopoverSubscription.preferenceKey))
        self.apiHealthMonitor = apiHealthMonitor
        healthHistoryURL = projectRoot.map { URL(fileURLWithPath: $0).appendingPathComponent(".local/state/emerald-health.sqlite3") }
        self.emeraldHealthMonitor = emeraldHealthMonitor ?? EmeraldHealthMonitor(preferences: preferences,
            history: EmeraldHistory(url: waitingForInteraction ? nil : healthHistoryURL))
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
        updateHealthConnections()
        updateAPIHealthUI()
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

    func observeCodexPace(_ snapshot: Snapshot) {
        let before = paceTracker
        for card in snapshot.cards {
            guard let quota = card.quota, quota.error.isEmpty, let updatedAt = quota.updatedAt else { continue }
            for window in quota.windows {
                let name: String
                if window.minutes == 300 { name = "5h" }
                else if window.minutes == 10080 { name = "weekly" }
                else { continue }
                paceTracker.record(
                    service: "codex",
                    accountID: card.name,
                    window: name,
                    remainingPercent: window.remainingPercent,
                    observedAt: updatedAt,
                    resetsAt: window.resetsAt,
                    estimated: false
                )
            }
        }
        if paceTracker != before, let paceCacheURL { paceTracker.save(to: paceCacheURL) }
    }

    func antigravityPaceAccountID(for snapshot: AntigravityQuotaSnapshot) -> String {
        snapshot.profileID
            ?? antigravityProfiles.first(where: \.isCurrent)?.id
            ?? snapshot.accountID
            ?? AntigravityQuotaSnapshot.currentAccountID
    }

    func observeAntigravityPace(_ snapshot: AntigravityQuotaSnapshot?) {
        guard let snapshot else { return }
        let accountID = antigravityPaceAccountID(for: snapshot)
        guard !accountID.isEmpty else { return }
        let before = paceTracker
        let observedAt = snapshot.fetchedAt.timeIntervalSince1970
        for pool in AntigravityPool.allCases {
            guard let group = pool.group(in: snapshot) else { continue }
            for window in ["5h", "weekly"] {
                guard let bucket = group.primaryBucket(window), let remaining = bucket.remainingPercent else { continue }
                paceTracker.record(
                    service: "antigravity",
                    accountID: accountID,
                    window: "\(pool.wakeKey):\(window)",
                    remainingPercent: remaining,
                    observedAt: observedAt,
                    resetsAt: bucket.resetTime?.timeIntervalSince1970,
                    estimated: false
                )
            }
        }
        if paceTracker != before, let paceCacheURL { paceTracker.save(to: paceCacheURL) }
    }

    func currentPaceForecasts(now: Date = Date()) -> [String: QuotaPaceForecast] {
        var result: [String: QuotaPaceForecast] = [:]
        for card in snapshot.cards {
            guard let quota = card.quota, quota.error.isEmpty else { continue }
            for (minutes, name) in [(300, "5h"), (10080, "weekly")] {
                guard let window = quota.windows.first(where: { $0.minutes == minutes }) else { continue }
                if window.estimatedReset(updatedAt: quota.updatedAt, now: now) { continue }
                if let forecast = paceTracker.forecast(
                    service: "codex",
                    accountID: card.name,
                    window: name,
                    currentPercent: window.remainingPercent,
                    resetsAt: window.resetsAt,
                    now: now
                ) {
                    result[QuotaPaceTracker.seriesKey(service: "codex", accountID: card.name, window: name)] = forecast
                }
            }
        }
        if let snap = antigravityState?.snapshot {
            let accountID = antigravityPaceAccountID(for: snap)
            for pool in AntigravityPool.allCases {
                guard let group = pool.group(in: snap) else { continue }
                for window in ["5h", "weekly"] {
                    guard let bucket = group.primaryBucket(window),
                          !bucket.estimatedReset(fetchedAt: snap.fetchedAt, now: now),
                          let remaining = bucket.remainingPercent else { continue }
                    let keyName = "\(pool.wakeKey):\(window)"
                    if let forecast = paceTracker.forecast(
                        service: "antigravity",
                        accountID: accountID,
                        window: keyName,
                        currentPercent: remaining,
                        resetsAt: bucket.resetTime?.timeIntervalSince1970,
                        now: now
                    ) {
                        result[QuotaPaceTracker.seriesKey(service: "antigravity", accountID: accountID, window: keyName)] = forecast
                    }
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
        installDesktopCardMenuObserver()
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
        if !waitingForInteraction { startBackgroundServices() }
        desktopCard.show()
        if let tab = pendingDesktopTab {
            pendingDesktopTab = nil
            openDesktopTab(tab)
        } else if CommandLine.arguments.contains("--show-settings") {
            show()
        }
    }

    func resumeAfterMigration() {
        guard waitingForInteraction else { return }
        waitingForInteraction = false
        emeraldHealthMonitor = EmeraldHealthMonitor(preferences: preferences, history: EmeraldHistory(url: healthHistoryURL))
        emeraldHealthMonitor.onChange = { [weak self] in self?.updateAPIHealthUI() }
        startBackgroundServices()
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
        syncAntigravityProfilesOnLaunch()
        render()
        pollQuotas()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.loginBridge.start(root: self.root, python: self.python)
            self.pollQuotas()
        }
        pollAntigravityQuota()
        antigravityPollTimer = Timer.scheduledTimer(withTimeInterval: Self.antigravityPollInterval, repeats: true) { [weak self] _ in
            self?.pollAntigravityQuota()
        }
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

    private func pollQuotas() {
        guard !systemAsleep, !waitingForInteraction else { return }
        if refreshingQuota || switchingAccount != nil || waking || handlingBankedReset {
            refresh()
        } else {
            refreshQuota(currentOnly: !popover.isShown)
        }
    }

    func pollAntigravityQuota() {
        guard !systemAsleep, !waitingForInteraction else { return }
        refreshAntigravityQuota()
    }

    private func refreshDesktopCardAccounts() {
        guard !systemAsleep else { return }
        let page = desktopCard.visiblePage
        if !page.codex.isEmpty {
            if refreshingQuota { codexVisibleRefreshPending = true }
            else { refreshQuota(currentOnly: true) }
        }
    }

    func dismissPanel() { panelHost.close() }

    @objc func toggle(_ button: NSStatusBarButton) {
        if NSApplication.shared.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "桌面卡片", action: nil, keyEquivalent: "").submenu = desktopCard.settingsMenu()
            menu.addItem(withTitle: "关于 \(AppBrand.name)", action: #selector(showAbout), keyEquivalent: "").target = self
            menu.addItem(.separator())
            let quit = menu.addItem(withTitle: "退出 \(AppBrand.name)", action: #selector(quit), keyEquivalent: "")
            quit.target = self
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
        } else if popover.isShown {
            dismissPanel()
        } else {
            show()
            refresh()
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
        resumeAfterMigration()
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
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        resetTimer?.invalidate()
        pollTimer?.invalidate()
        antigravityPollTimer?.invalidate()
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

    func publishPopover() {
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
        data.paceForecasts = currentPaceForecasts()
        data.codexRecommendation = computeCodexRecommendation(for: data)
        data.providerStatuses = providerStatusMonitor.statuses
        panelModel.data = data
        let now = Date()
        let card = LimitArcWidgetSnapshot(popover: data, now: now)
        updateStatusItemIcon(now: now)
        desktopCard.update(card, orbCandidates: data.orbCandidates(for: card, now: now))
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
        case .moreSettings:
            panelHost.showMenu(buildSettingsMenu())
        case .statistics:
            showEmeraldStatistics()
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
        guard snapshot.currentIsAPI != true, let currentID = snapshot.currentName else { return nil }
        let candidates: [SmartSwitchCandidate] = snapshot.deduplicatedCards.map { card in
            let quota = card.quota
            let five = quota?.windows.first(where: { $0.minutes == 300 })
            let week = quota?.windows.first(where: { $0.minutes == 10080 })
            return SmartSwitchCandidate(
                id: card.name,
                title: data.codexTitle(card),
                fiveHourPercent: five?.displayedPercent(updatedAt: quota?.updatedAt, now: now),
                weeklyPercent: week?.displayedPercent(updatedAt: quota?.updatedAt, now: now),
                hasError: !(quota?.error.isEmpty ?? true),
                updatedAt: quota?.updatedAt,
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

    func installDesktopCardMenuObserver() {
        NotificationCenter.default.addObserver(self, selector: #selector(addDesktopCardMenu(_:)),
                                               name: NSMenu.didAddItemNotification, object: nil)
    }

    @objc private func addDesktopCardMenu(_ notification: Notification) {
        // Attach to the existing native More menu as it is assembled, before AppKit tracks it.
        guard let menu = notification.object as? NSMenu,
              menu.identifier?.rawValue == "popover-more-menu",
              menu.item(withTitle: "桌面卡片") == nil,
              let settings = menu.item(withTitle: "更多设置…") else { return }
        let item = NSMenuItem(title: "桌面卡片", action: nil, keyEquivalent: "")
        item.submenu = desktopCard.settingsMenu()
        menu.insertItem(item, at: menu.index(of: settings))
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
        syncAccountManagerModel()
        publishPopover()
    }

    @objc private func systemWillSleep() {
        systemAsleep = true
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        emeraldHealthMonitor.willSleep()
    }

    @objc private func systemDidWake() {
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
            self.render()
            if poolResets.contains(next) {
                self.publishPopover()
                self.refreshAntigravityQuota(cachedOnly: true)
            }
            if resets.contains(next) { self.refreshQuota(currentOnly: !self.popover.isShown) }
        }
    }

    func refreshQuota(force: Bool = false, currentOnly: Bool = false) {
        guard !refreshingQuota, switchingAccount == nil, !waking, !handlingBankedReset else { return }
        let generation = identityGeneration
        refreshingQuota = true
        render()
        var arguments = force ? ["--force"] : []
        if currentOnly {
            arguments += desktopCard.visiblePage.codex.map { "--visible-account=\($0.id)" }
        }
        backend(currentOnly ? "quota-current" : "quota-refresh", arguments: arguments) { code, output in
            self.refreshingQuota = false
            let repeatForVisible = self.codexVisibleRefreshPending
            self.codexVisibleRefreshPending = false
            guard generation == self.identityGeneration else {
                self.refreshQuota(currentOnly: true)
                return
            }
            if code == 0, let data = output.data(using: .utf8),
               let value = try? JSONDecoder().decode(Snapshot.self, from: data) {
                self.snapshot = value
                self.quotaRefreshError = nil
            } else {
                self.message = "额度暂时无法更新，请稍后重试。"
                self.quotaRefreshError = self.message
            }
            self.render()
            if repeatForVisible && !self.systemAsleep && !self.desktopCard.visiblePage.codex.isEmpty {
                self.refreshQuota(currentOnly: true)
            }
        }
    }

    func refresh() {
        guard !refreshing, switchingAccount == nil else { return }
        let generation = identityGeneration
        refreshing = true
        backend("status") { code, output in
            self.refreshing = false
            guard generation == self.identityGeneration else {
                self.refresh()
                return
            }
            if code == 0, let data = output.data(using: .utf8),
               let value = try? JSONDecoder().decode(Snapshot.self, from: data) {
                self.snapshot = value
            } else if !self.authorizing {
                self.message = "暂时无法读取账户，请重新打开卡片重试。"
            }
            self.render()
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

    func buildSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let manageAccounts = menu.addItem(withTitle: "账号管理…", action: #selector(openAccountManager), keyEquivalent: ",")
        manageAccounts.target = self
        manageAccounts.isEnabled = !authorizing && switchingAccount == nil && !agyActionBusy
        manageAccounts.toolTip = "统一添加、移除或管理 ChatGPT、Antigravity 与自定义 API 账号"

        menu.addItem(withTitle: "面板外观", action: nil, keyEquivalent: "").submenu = buildPanelAppearanceMenu()
        menu.addItem(withTitle: "桌面卡片", action: nil, keyEquivalent: "").submenu = desktopCard.settingsMenu()
        let autoPoll = menu.addItem(withTitle: "Antigravity 后台轮询（每 15 分钟）",
                                    action: #selector(toggleAntigravityManualRefreshOnly), keyEquivalent: "")
        autoPoll.target = self
        autoPoll.state = antigravityManualRefreshOnly ? .off : .on
        autoPoll.toolTip = "默认关闭（仅在按 ⌘R 或点刷新时查询）。开启后每 15 分钟低频刷新当前已登录账号额度。"
        menu.addItem(withTitle: "通知提醒", action: nil, keyEquivalent: "").submenu = buildNotificationMenu()

        let login = menu.addItem(withTitle: "登录时启动", action: #selector(toggleLoginMenu), keyEquivalent: "")
        login.target = self
        login.state = snapshot.launchAtLogin ? .on : .off
        login.isEnabled = !updatingLogin

        menu.addItem(.separator())

        let diagnosticsMenu = NSMenu(title: "唤醒与诊断")
        diagnosticsMenu.autoenablesItems = false

        let scheduleItem = diagnosticsMenu.addItem(withTitle: "定时唤醒设置…", action: #selector(editSchedule), keyEquivalent: "")
        scheduleItem.target = self
        scheduleItem.isEnabled = panelModel.data.canEditSchedule
        scheduleItem.toolTip = "设置两个服务共用的每日定时时段（重置时间使用本地时区）"

        diagnosticsMenu.addItem(.separator())

        let codexWakeTitle = waking ? "唤醒操作执行中…" : "手动运行 Codex 唤醒…"
        let manualCodex = diagnosticsMenu.addItem(withTitle: codexWakeTitle, action: #selector(wakeNowCodex), keyEquivalent: "")
        manualCodex.target = self
        manualCodex.isEnabled = !waking && !readingDetails && !refreshingQuota && snapshot.cards.contains { $0.active == true }
        manualCodex.toolTip = "先核验真实额度，再按需发送最小 Codex 请求；不计入今日时段。"

        let agyWakeTitle = waking ? "唤醒操作执行中…" : "手动运行 Antigravity 唤醒…"
        let manualAgy = diagnosticsMenu.addItem(withTitle: agyWakeTitle, action: #selector(wakeNowAntigravity), keyEquivalent: "")
        manualAgy.target = self
        let hasAgyTargets = snapshot.agyWake?.enabled == true && !(snapshot.agyWake?.targets.isEmpty ?? true)
        manualAgy.isEnabled = !waking && !readingDetails && !antigravityReading && hasAgyTargets
        manualAgy.toolTip = "先核验真实额度，再按需发送最小 Antigravity 请求；不计入今日时段。"

        diagnosticsMenu.addItem(.separator())

        let codexLogs = diagnosticsMenu.addItem(withTitle: "Codex 最近执行详情…", action: #selector(showLatestCodexExecution), keyEquivalent: "")
        codexLogs.target = self
        codexLogs.isEnabled = !readingDetails && !waking

        let agyLogs = diagnosticsMenu.addItem(withTitle: "Antigravity 最近执行详情…", action: #selector(showLatestAntigravityExecution), keyEquivalent: "")
        agyLogs.target = self
        agyLogs.isEnabled = !readingDetails && !waking

        let usageStatsItem = diagnosticsMenu.addItem(withTitle: "Codex 本地用量统计…", action: #selector(showLocalUsageStats), keyEquivalent: "")
        usageStatsItem.target = self
        usageStatsItem.isEnabled = !readingDetails && !waking
        usageStatsItem.toolTip = "只读扫描本地 Codex 日志，汇总最近 7 天请求与活跃度（不发送网络请求）。"

        if monitoredConnection != nil {
            diagnosticsMenu.addItem(.separator())
            let emeraldChecks = diagnosticsMenu.addItem(withTitle: "监控连接自动检测（每 5 分钟）",
                                                         action: #selector(toggleEmeraldChecks), keyEquivalent: "")
            emeraldChecks.target = self
            emeraldChecks.state = emeraldHealthMonitor.enabled ? .on : .off
            emeraldChecks.toolTip = "发送最小生成请求，可能消耗额度。"

            let check = diagnosticsMenu.addItem(withTitle: "立即检测监控连接", action: #selector(checkEmeraldNow), keyEquivalent: "")
            check.target = self
            check.isEnabled = emeraldHealthMonitor.snapshot().canCheck
        }

        menu.addItem(withTitle: "唤醒与诊断", action: nil, keyEquivalent: "").submenu = diagnosticsMenu

        menu.addItem(.separator())
        menu.addItem(withTitle: "关于 \(AppBrand.name)", action: #selector(showAbout), keyEquivalent: "").target = self
        let quit = menu.addItem(withTitle: "退出 \(AppBrand.name)", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        return menu
    }

    @objc func toggleAntigravityManualRefreshOnly() {
        preferences.set(!antigravityManualRefreshOnly, forKey: "antigravityManualRefreshOnly")
        if antigravityManualRefreshOnly && agyRefreshingAutomatically {
            antigravityRefreshTask?.cancel()
        } else {
            refreshAntigravityQuota(cachedOnly: true)
        }
    }

    private func buildPanelAppearanceMenu() -> NSMenu {
        let menu = NSMenu()
        for mode in PopoverAppearanceMode.allCases {
            let item = menu.addItem(withTitle: mode.title, action: #selector(changePanelAppearance(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = panelAppearance == mode ? .on : .off
        }
        menu.addItem(.separator())
        for palette in PopoverPalette.allCases {
            let item = menu.addItem(withTitle: palette.title, action: #selector(changePanelPalette(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = palette.rawValue
            item.state = panelModel.palette == palette ? .on : .off
        }
        return menu
    }

    private func buildNotificationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let settings = notificationManager.settings
        let master = menu.addItem(withTitle: "启用系统通知", action: #selector(toggleNotificationsEnabled), keyEquivalent: "")
        master.target = self
        master.state = settings.enabled ? .on : .off
        menu.addItem(.separator())
        var items: [(String, Selector, Bool)] = [
            ("低额度预警（≤ 20% / 5%）", #selector(toggleLowQuotaNotifications), settings.lowQuota),
            ("额度重置恢复提醒", #selector(toggleRecoveryNotifications), settings.resetRecovery),
            ("定时唤醒失败提醒", #selector(toggleWakeFailureNotifications), settings.wakeFailures),
        ]
        if monitoredConnection != nil {
            items.append(("监控连接断连与恢复", #selector(toggleEmeraldNotifications), settings.emeraldOutage))
        }
        for (title, action, on) in items {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            item.isEnabled = settings.enabled
        }
        return menu
    }

    @objc private func toggleNotificationsEnabled() { notificationManager.update { $0.enabled.toggle() } }
    @objc private func toggleLowQuotaNotifications() { notificationManager.update { $0.lowQuota.toggle() } }
    @objc private func toggleRecoveryNotifications() { notificationManager.update { $0.resetRecovery.toggle() } }
    @objc private func toggleWakeFailureNotifications() { notificationManager.update { $0.wakeFailures.toggle() } }
    @objc private func toggleEmeraldNotifications() { notificationManager.update { $0.emeraldOutage.toggle() } }

    func observeCodexNotifications(_ snapshot: Snapshot) {
        let now = Date()
        if snapshot.currentIsAPI != true,
           let current = snapshot.currentName,
           let card = snapshot.cards.first(where: { $0.name == current }),
           let quota = card.quota, quota.error.isEmpty {
            let label = card.displayName?.isEmpty == false ? card.displayName! : (card.email.components(separatedBy: "@").first ?? card.name)
            var inputs: [QuotaAlertInput] = []
            for (minutes, key, title) in [(300, "5h", "5 小时"), (10080, "weekly", "每周")] {
                if let window = quota.windows.first(where: { $0.minutes == minutes }) {
                    inputs.append(QuotaAlertInput(
                        service: "Codex",
                        accountKey: card.name,
                        accountLabel: label,
                        windowKey: key,
                        windowLabel: title,
                        percent: window.remainingPercent,
                        resetsAt: window.resetsAt,
                        estimated: window.estimatedReset(updatedAt: quota.updatedAt, now: now)
                    ))
                }
            }
            notificationManager.observeQuotas(inputs, now: now)
        }
        var wakeInputs: [WakePeriodAlertInput] = []
        for period in snapshot.today?.periods ?? [] {
            wakeInputs.append(WakePeriodAlertInput(service: "Codex", periodTime: period.time, state: period.state, text: period.text))
        }
        for period in snapshot.agyWake?.today?.periods ?? [] {
            wakeInputs.append(WakePeriodAlertInput(service: "Antigravity", periodTime: period.time, state: period.state, text: period.text))
        }
        notificationManager.observeWakePeriods(wakeInputs, now: now)
    }

    func observeAntigravityNotifications(_ snapshot: AntigravityQuotaSnapshot?) {
        guard let snapshot else { return }
        let activeProfile = antigravityProfiles.first(where: \.isCurrent)
        let accountID = activeProfile?.id ?? snapshot.accountID ?? AntigravityQuotaSnapshot.currentAccountID
        let now = Date()
        let label = activeProfile?.effectiveTitle ?? "当前 CLI"
        var inputs: [QuotaAlertInput] = []
        for pool in AntigravityPool.allCases {
            guard let group = pool.group(in: snapshot) else { continue }
            for (window, title) in [("5h", "\(pool.title) 5h"), ("weekly", "\(pool.title) 每周")] {
                guard let bucket = group.primaryBucket(window), let remaining = bucket.remainingPercent else { continue }
                inputs.append(QuotaAlertInput(
                    service: "Antigravity",
                    accountKey: accountID,
                    accountLabel: label,
                    windowKey: "\(pool.wakeKey):\(window)",
                    windowLabel: title,
                    percent: remaining,
                    resetsAt: bucket.resetTime?.timeIntervalSince1970,
                    estimated: bucket.estimatedReset(fetchedAt: snapshot.fetchedAt, now: now)
                ))
            }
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

    @objc private func changePanelAppearance(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PopoverAppearanceMode(rawValue: raw) else { return }
        preferences.set(raw, forKey: Self.panelAppearanceKey)
        popover.appearance = mode.nativeAppearance
    }

    @objc private func changePanelPalette(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let palette = PopoverPalette(rawValue: raw) else { return }
        panelModel.palette = palette
        preferences.set(raw, forKey: Self.panelPaletteKey)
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

    @objc func toggleLoginMenu() { setLoginEnabled(!snapshot.launchAtLogin) }
    func setMonitoredRouteAutomaticChecks(_ enabled: Bool) {
        guard monitoredConnection != nil else { return }
        emeraldHealthMonitor.setEnabled(enabled)
    }

    @objc func toggleEmeraldChecks() { setMonitoredRouteAutomaticChecks(!emeraldHealthMonitor.enabled) }

    func setLoginEnabled(_ enabled: Bool) {
        guard !updatingLogin else { return }
        updatingLogin = true
        backend(enabled ? "login-on" : "login-off") { code, output in
            self.updatingLogin = false
            if code == 0 { self.snapshot.launchAtLogin = enabled }
            self.message = code == 0 ? "" : output
            self.render()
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
