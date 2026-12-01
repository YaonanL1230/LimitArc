import AppKit

private let agyFixture = """
{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
    {"name":"Gemini Models","description":"Models within this group: Gemini 3.8 Flash","buckets":[
        {"id":"long","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.45,"reset_time":"2026-11-24T16:00:00Z"},
        {"id":"short","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.75,"reset_time":"2026-11-21T07:30:00Z"}
    ]},
    {"name":"Claude and GPT models","description":"Models within this group: Claude Sonnet 4.6, Claude Opus 4.6, GPT-OSS 120B","buckets":[
        {"id":"short","name":"5-hour quota","window":"5h","remaining_fraction":0.04},
        {"id":"long","name":"Weekly quota","window":"weekly"}
    ]}
]}}}
"""

private final class MenuTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date.now
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

@MainActor func checkAntigravityMenu(codex: Snapshot) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("agy")
    let reads = directory.appendingPathComponent("calls")
    let failure = directory.appendingPathComponent("fail")
    try agyFixture.write(to: directory.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import sys, time
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('1.5.9')
        sys.exit(0)
    assert sys.argv[1:5] == ['-p', '/usage', '--output-format', 'json']
    with (root / 'calls').open('a') as log:
        print('usage', file=log)
    time.sleep(0.2)
    if (root / 'fail').exists():
        sys.exit(1)
    print((root / 'usage.json').read_text())
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let clock = MenuTestClock()
    let visibleFrame = NSRect(x: -500, y: 80, width: 500, height: 690)
    let cacheURL = directory.appendingPathComponent("cache.json")
    let suite = UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    func provider() -> GoogleAntigravityQuotaProvider {
        GoogleAntigravityQuotaProvider(executableURL: executable, cacheURL: cacheURL, now: { clock.now() })
    }
    let menu = MenuApp(antigravityProvider: provider(), preferences: preferences,
                       menuVisibleFrame: { _ in visibleFrame })
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    menu.snapshot = codex
    menu.panelModel.select(.codex)
    let fixture = PopoverFixture(host: menu.panelHost)
    defer { fixture.close() }

    assert(MenuApp.antigravityPollInterval == 900)
    menu.pollAntigravityQuota()
    try await waitForMenu(timeout: 10) { FileManager.default.fileExists(atPath: reads.path) }
    fixture.sendKey("3")
    assert(menu.panelModel.data.refreshingAntigravity)
    fixture.sendKey("2")
    fixture.sendKey("3")
    try await waitForMenu { menu.antigravityState?.snapshot != nil && menu.antigravityRefreshTask == nil }
    assert((try? String(contentsOf: reads, encoding: .utf8)) == "usage\n")
    assert(menu.snapshot.currentName == codex.currentName && !menu.refreshingQuota && !menu.refreshing)
    let data = menu.panelModel.data
    let gemini = data.antigravityQuota(.gemini, now: Date())
    let claude = data.antigravityQuota(.claudeGPT, now: Date())
    assert(gemini.fiveHour.percent == 75 && gemini.weekly.percent == 45)
    assert(claude.fiveHour.percent == 4 && claude.weekly.percent == nil)
    assert(data.lowestQuota(for: .antigravity, now: Date()).percent == 4)
    assert(claude.fiveHour.warning == .critical)
    assert(data.wakeTimes == ["06:00", "11:30"])
    try await waitForMenu { fixture.scrollView?.documentView?.bounds.height ?? 0 >= 35 }
    assert(fixture.view.bounds.width == 368 && fixture.view.bounds.height <= visibleFrame.height - 36)
    assertLimitArcStatusItem(menu)
    try savePopoverPreview(fixture.view, as: "Antigravity-Light")
    try savePopoverPreview(fixture.view, as: "Antigravity-Dark", appearance: .darkAqua)

    clock.advance(21)
    fixture.sendKey("2")
    fixture.sendKey("3")
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert((try? String(contentsOf: reads, encoding: .utf8)) == "usage\n")

    // Refresh only this service and keep its successful reading on failure.
    let fresh = menu.antigravityState?.snapshot
    clock.advance(601)
    try "".write(to: failure, atomically: true, encoding: .utf8)
    fixture.sendKey("r")
    assert(!menu.refreshingQuota && menu.switchingAccount == nil)
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.lastError != nil }
    assert(menu.panelModel.data.antigravityState?.lastError != nil)
    assert(menu.antigravityState?.snapshot == fresh && menu.snapshot.currentName == codex.currentName)
    assert((try? String(contentsOf: reads, encoding: .utf8)) == "usage\nusage\n")

    // The restart frame retains both pools, including before the refresh finishes.
    preferences.set("antigravity", forKey: "menuBarDisplayMode") // Legacy preference.
    let restarted = MenuApp(antigravityProvider: provider(), preferences: preferences)
    restarted.item = menu.item
    restarted.snapshot = codex
    restarted.panelModel.select(.antigravity)
    assert(restarted.panelModel.data.antigravityState?.snapshot == fresh)
    assertLimitArcStatusItem(restarted)
    try await waitForMenu { restarted.antigravityRefreshTask == nil }
    assert(restarted.antigravityState?.snapshot == fresh)
    restarted.panelModel.select(.codex)
    assertLimitArcStatusItem(restarted)
    try FileManager.default.removeItem(at: failure)
    func poll(_ response: String) async throws {
        clock.advance(30)
        try response.write(to: directory.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
        restarted.pollAntigravityQuota()
        try await waitForMenu { restarted.antigravityRefreshTask == nil }
    }
    let claudeDrop = agyFixture.replacingOccurrences(of: "0.04", with: "0.03")
    try await poll(claudeDrop)
    assert(restarted.panelModel.selection.tile == .codex)
    assert(restarted.panelModel.data.antigravityQuota(.claudeGPT, now: clock.now()).fiveHour.percent == 3)
    assertLimitArcStatusItem(restarted)
    let geminiDrop = claudeDrop.replacingOccurrences(of: "0.45", with: "0.44")
    try await poll(geminiDrop)
    assert(restarted.panelModel.data.antigravityQuota(.gemini, now: clock.now()).weekly.percent == 44)
    assertLimitArcStatusItem(restarted)

    fixture.close()
    try await checkSingleSessionControlsAndRestriction(codex: codex, preferences: preferences)
    try await checkFullAntigravityLayout(codex: codex)
    checkAntigravityReadings()
    print("Antigravity popover checks passed: cache, refresh shortcuts, balance and reset formatting, and the fixed menu bar icon.")
}

@MainActor private func checkSingleSessionControlsAndRestriction(codex: Snapshot, preferences: UserDefaults) async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let executable = temp.appendingPathComponent("agy")
    let failRestricted = temp.appendingPathComponent("restrict")
    let callsFile = temp.appendingPathComponent("calls")
    try agyFixture.write(to: temp.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import sys
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('1.5.20')
        sys.exit(0)
    with (root / 'calls').open('a') as log:
        print('usage', file=log)
    if (root / 'restrict').exists():
        print('HTTP 403: PERMISSION_DENIED (TOS_VIOLATION)', file=sys.stderr)
        sys.exit(1)
    print((root / 'usage.json').read_text())
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let quotaClock = MenuTestClock()
    let restriction = AntigravityRequestGuard(
        directory: temp.appendingPathComponent("restrictions"),
        accountID: AntigravityQuotaSnapshot.currentAccountID
    )
    let provider = GoogleAntigravityQuotaProvider(
        executableURL: executable,
        cacheURL: temp.appendingPathComponent("current.json"),
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        requestGuard: restriction,
        now: { quotaClock.now() }
    )
    let menu = MenuApp(antigravityProvider: provider, preferences: preferences)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    let fixture = PopoverFixture(host: menu.panelHost)
    defer { fixture.close() }
    fixture.sendKey("3")
    try await waitForMenu { fixture.moreButtonFrame != nil && menu.antigravityRefreshTask == nil }
    assert(menu.panelModel.data.quickSwitchChoices(for: .antigravity).isEmpty)

    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.snapshot != nil }
    let firstFetch = menu.antigravityState?.snapshot?.fetchedAt
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\n")

    // Toggling manual-only mode skips automatic polls while keeping explicit Cmd+R manual refresh active.
    let manualOnlyTitle = "Antigravity 仅手动刷新（关闭后台轮询）"
    assert(menu.buildSettingsMenu().item(withTitle: manualOnlyTitle)?.state == .off)
    quotaClock.advance(35)
    menu.toggleAntigravityManualRefreshOnly()
    assert(preferences.bool(forKey: "antigravityManualRefreshOnly"))
    assert(menu.buildSettingsMenu().item(withTitle: manualOnlyTitle)?.state == .on)
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(menu.antigravityState?.snapshot?.fetchedAt == firstFetch)
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\n")

    // Verify 403 restriction pauses automatic refreshes until manual recovery succeeds.
    try Data("1".utf8).write(to: failRestricted)
    fixture.sendKey("r")
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.lastError == .providerRestricted }
    assert(AntigravityQuotaPresentation(state: menu.antigravityState, isRefreshing: false)
        .connectionStatus.text == "服务商限制 · 自动请求已暂停")

    try await waitForMenu { fixture.moreButtonFrame != nil }
    fixture.chooseMoreItem("打开账号管理设置…")
    try await waitForMenu { menu.accountManagerWindow?.isVisible == true }
    let manager = menu.accountManagerModel!
    assert(manager.antigravityProviderRestricted)
    assert(manager.antigravityQuotaSummary.contains("Gemini 5h"))

    try FileManager.default.removeItem(at: failRestricted)
    quotaClock.advance(35)
    manager.onRecoverAntigravity?()
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.lastError == nil }
    assert(!manager.antigravityProviderRestricted)
    menu.accountManagerWindow?.close()
    menu.toggleAntigravityManualRefreshOnly()

    // Subscription tier badge renders only when reported.
    let proSnapshot = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: menu.antigravityState?.snapshot?.groups ?? [],
        fetchedAt: quotaClock.now(),
        subscriptionTier: "Google AI Pro"
    )
    let proState = AntigravityQuotaState(status: .success, snapshot: proSnapshot, isStale: false, lastError: nil, retryAt: nil)
    assert(AntigravityQuotaPresentation(state: proState, isRefreshing: false).subscriptionTierLabel == "pro")
    let tierlessState = AntigravityQuotaState(
        status: .success,
        snapshot: AntigravityQuotaSnapshot(accountID: AntigravityQuotaSnapshot.currentAccountID, groups: proSnapshot.groups, fetchedAt: quotaClock.now()),
        isStale: false, lastError: nil, retryAt: nil
    )
    assert(AntigravityQuotaPresentation(state: tierlessState, isRefreshing: false).subscriptionTierLabel == nil)

    // Scheduled wake status and single-session target lookup.
    menu.snapshot.agyWake = AntigravityWakeSnapshot(
        enabled: true,
        onlySlot: nil,
        targets: [AntigravityWakeTarget(accountID: AntigravityQuotaSnapshot.currentAccountID, pool: "gemini", model: "gemini-3.8-flash-medium")],
        today: TodayStatus(
            state: "succeeded",
            text: "今日完成 2/2",
            details: "测试详情",
            periods: [
                PeriodStatus(time: "06:00", state: "succeeded", text: "已执行", details: nil),
                PeriodStatus(time: "11:30", state: "succeeded", text: "窗口已开启", details: nil),
            ]
        )
    )
    menu.render()
    assert(menu.buildSettingsMenu().item(withTitle: "唤醒与诊断")?.submenu?.item(withTitle: "手动运行 Antigravity 唤醒…")?.isEnabled == true)
    assert(menu.panelModel.data.wakeModel(.gemini) == "gemini-3.8-flash-medium")
    assert(menu.panelModel.data.wakeModel(.claudeGPT) == nil)
    assert(menu.panelModel.data.period("11:30", for: .antigravity).text == "窗口已开启")
    print("Antigravity single-session checks passed: manual-only mode, 403 restriction recovery, tierless display, and wake controls.")
}

@MainActor private func checkFullAntigravityLayout(codex: Snapshot) async throws {
    let model = PopoverViewModel()
    model.data.snapshot = codex
    model.data.antigravityAvailable = true

    let fetchedAt = Date()
    let geminiFiveHourReset = fetchedAt.addingTimeInterval(3600)
    let geminiWeeklyReset = fetchedAt.addingTimeInterval(172800)
    let claudeFiveHourReset = fetchedAt.addingTimeInterval(9000)
    let claudeWeeklyReset = fetchedAt.addingTimeInterval(345600)
    let groups = try AntigravityUsageJSON.parse(Data(agyFixture.utf8))
    func state(gemini: Double, claude: Double, claudeWeekly: Double? = nil) -> AntigravityQuotaState {
        let groups = groups.enumerated().map { index, group in
            let buckets = group.buckets.map { bucket in
                let claudeFiveHour = index == 1 && bucket.window == "5h"
                let fraction = index == 1 && bucket.window == "weekly" ? (claudeWeekly ?? gemini)
                    : claudeFiveHour ? claude : gemini
                let reset: Date
                switch (index, bucket.window) {
                case (0, "5h"): reset = geminiFiveHourReset
                case (0, _): reset = geminiWeeklyReset
                case (1, "5h"): reset = claudeFiveHourReset
                default: reset = claudeWeeklyReset
                }
                return AntigravityQuotaBucket(id: bucket.id, name: bucket.name, window: bucket.window,
                                             remainingFraction: fraction, resetTime: reset)
            }
            return AntigravityQuotaGroup(id: group.id, name: group.name, description: group.description, buckets: buckets)
        }
        let snapshot = AntigravityQuotaSnapshot(accountID: AntigravityQuotaSnapshot.currentAccountID, groups: groups,
                                               fetchedAt: fetchedAt, subscriptionTier: "Google AI Pro")
        return AntigravityQuotaState(status: .success, snapshot: snapshot, isStale: false, lastError: nil, retryAt: nil)
    }
    model.data.antigravityState = state(gemini: 1, claude: 0.91)
    model.select(.antigravity)
    var frame = NSRect(x: 0, y: 0, width: 1280, height: 900)
    let fixture = PopoverFixture(host: PopoverHost(model: model, visibleFrame: { frame }))
    defer { fixture.close() }
    func height() -> CGFloat { fixture.scrollView?.documentView?.bounds.height ?? 0 }
    try await waitForMenu {
        guard let scroll = fixture.scrollView else { return false }
        return fixture.view.bounds.width == 368 && height() > 120 && scroll.documentVisibleRect.height >= height() - 1
    }
    let documentHeight = height()
    assert(documentHeight < 180, "Single current CLI session fits cleanly in compact height")
    try savePopoverPreview(fixture.view, as: "Antigravity-100-Light")
    try savePopoverPreview(fixture.view, as: "Antigravity-100-Dark", appearance: .darkAqua)
    let firstQuota = model.data.antigravityState?.snapshot
    let gemini = PopoverQuotaPair(pool: .gemini, quota: firstQuota, now: fetchedAt)
    let claude = PopoverQuotaPair(pool: .claudeGPT, quota: firstQuota, now: fetchedAt)
    assert(gemini.fiveHour.resetText(for: .fiveHour, now: fetchedAt) == "1h 后")
    assert(gemini.weekly.resetText(for: .weekly, now: fetchedAt) == QuotaDisplayTime.compactTimestamp(geminiWeeklyReset))
    assert(claude.fiveHour.resetText(for: .fiveHour, now: fetchedAt) == "2h 30m 后")
    assert(claude.weekly.resetText(for: .weekly, now: fetchedAt) == QuotaDisplayTime.compactTimestamp(claudeWeeklyReset))
    var weeklyData = model.data
    weeklyData.antigravityState = state(gemini: 1, claude: 1, claudeWeekly: 0.03)
    let weekly = weeklyData.lowestQuota(for: .antigravity, now: fetchedAt)
    assert(weekly.percent == 3 && weekly.warning == .critical)

    frame.size.width = 319
    fixture.host.synchronizeSize()
    try await waitForMenu { fixture.view.bounds.width == 303 && height() > 100 }
    assert(abs(documentHeight - height()) < 1, "The reset labels and percentages fit on their individual rows at 303 pt")
    try savePopoverPreview(fixture.view, as: "Antigravity-Quotas-Narrow")
    model.data.antigravityState = state(gemini: 0.99, claude: 0.91)
    try await Task.sleep(for: .milliseconds(80))
    assert(abs(documentHeight - height()) < 1, "100% and 99% occupy the same rendered line height")
    model.data.antigravityState = state(gemini: 1, claude: 1)
    try await Task.sleep(for: .milliseconds(80))
    assert(abs(documentHeight - height()) < 1, "Full quota does not hide a row's reset time")
    print("Antigravity layout passed: compact icon-led pool sections and per-row reset times at 368 and 303 pt.")

    let full = QuotaWindow(minutes: 300, remainingPercent: 100, resetsAt: nil)
    let low = QuotaWindow(minutes: 10080, remainingPercent: 8, resetsAt: nil)
    model.data.snapshot.cards[0].quota = QuotaSnapshot(windows: [full, low], updatedAt: fetchedAt.timeIntervalSince1970,
                                                       error: "", stale: false)
    model.data.snapshot.cards[1].quota = QuotaSnapshot(windows: [
        QuotaWindow(minutes: 300, remainingPercent: 8, resetsAt: nil),
        QuotaWindow(minutes: 10080, remainingPercent: 100, resetsAt: nil),
    ], updatedAt: fetchedAt.timeIntervalSince1970, error: "", stale: false)
    model.data.antigravityState = state(gemini: 1, claude: 1, claudeWeekly: 0.04)
    model.select(.overview)
    try await waitForMenu {
        guard let scroll = fixture.scrollView else { return false }
        return fixture.quickSwitch == nil && height() > 160 && scroll.documentVisibleRect.height >= height() - 1
    }
    let narrowOverviewHeight = height()
    try savePopoverPreview(fixture.view, as: "Overview-Quotas-Narrow")
    frame.size.width = 1280
    fixture.host.synchronizeSize()
    try await waitForMenu {
        guard let scroll = fixture.scrollView else { return false }
        let overviewHeight = height()
        return fixture.view.bounds.width == 368 && overviewHeight > 160 && overviewHeight < narrowOverviewHeight - 10
            && abs(scroll.bounds.height - overviewHeight) < 2
    }
    try savePopoverPreview(fixture.view, as: "Overview-Quotas-Light")
    try savePopoverPreview(fixture.view, as: "Overview-Quotas-Dark", appearance: .darkAqua)
    model.palette = .graphite
    try savePopoverPreview(fixture.view, as: "Overview-Graphite-Light")
    try savePopoverPreview(fixture.view, as: "Overview-Graphite-Dark", appearance: .darkAqua)
    print("Overview layout passed: narrow pool rows keep the names and quota columns on separate lines.")
}

@MainActor private func checkAntigravityReadings() {
    let groups = try! AntigravityUsageJSON.parse(Data(agyFixture.utf8))
    let reset = groups[0].buckets[1].resetTime!
    assert(QuotaDisplayTime.formatter(timeZone: TimeZone(identifier: "America/Chicago")!).string(from: reset) == "11月21日 01:30")
    assert(QuotaDisplayTime.formatter(timeZone: TimeZone(identifier: "Asia/Shanghai")!).string(from: reset) == "11月21日 15:30")
    for (status, error, expected, recovery) in [
        (AntigravityQuotaState.Status.cliUnavailable, AntigravityQuotaError.executableUnavailable, "CLI 未安装", "安装 Antigravity CLI 后刷新。"),
        (.cliUnavailable, .unsupportedVersion, "CLI 版本不支持", "更新 Antigravity CLI 后刷新。"),
        (.authenticationRequired, .authenticationRequired, "CLI 未登录", "在 Antigravity CLI 中登录后刷新。"),
        (.failed, .commandFailed, "读取失败", "请稍后重试。"),
    ] {
        let state = AntigravityQuotaState(status: status, snapshot: nil, isStale: false, lastError: error, retryAt: nil)
        let presentation = AntigravityQuotaPresentation(state: state, isRefreshing: false)
        assert(presentation.connectionStatus.text == expected)
        assert(presentation.emptyListMessage == recovery)
    }
    assert(AntigravityQuotaPresentation(state: nil, isRefreshing: true).emptyListMessage == "正在读取模型额度…")

    let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
    let groupID = groups[0].id
    let liveGroups = [AntigravityQuotaGroup(
        id: groupID,
        name: "Gemini Models",
        description: "Models within this group: Gemini 3.8 Flash",
        buckets: [
            AntigravityQuotaBucket(id: .init(group: groupID, bucketID: "short", occurrence: 0), name: nil,
                                   window: "5h", remainingFraction: 0.76, resetTime: baseNow.addingTimeInterval(7_500)),
            AntigravityQuotaBucket(id: .init(group: groupID, bucketID: "long", occurrence: 0), name: nil,
                                   window: "weekly", remainingFraction: 0.94, resetTime: baseNow.addingTimeInterval(500_000)),
        ]
    )]

    let snapshot = AntigravityQuotaSnapshot(groups: liveGroups, fetchedAt: baseNow)
    let live = PopoverQuotaPair(pool: .gemini, quota: snapshot, now: baseNow)
    assert(live.fiveHour.warning == nil && live.weekly.warning == nil)
    assert(live.fiveHour.resetHelp != live.weekly.resetHelp)
    assert(live.fiveHour.resetText(for: .fiveHour, now: baseNow) == "2h 05m 后")
    assert(live.weekly.resetText(for: .weekly, now: baseNow) == QuotaDisplayTime.compactTimestamp(baseNow.addingTimeInterval(500_000)))
    assert(live.fiveHour.resetText(for: .fiveHour, now: baseNow.addingTimeInterval(60)) == "2h 04m 后")
    let expiry = baseNow.addingTimeInterval(7_501)
    let estimated = PopoverQuotaPair(pool: .gemini, quota: snapshot, now: expiry)
    assert(estimated.fiveHour.estimated && estimated.fiveHour.percent == 100 && estimated.weekly.percent == 94)
    assert(liveGroups[0].buckets[0].displayedPercent(fetchedAt: expiry, now: expiry) == 76)
}

@MainActor private func waitForMenu(timeout: TimeInterval = 3, line: UInt = #line, _ test: () -> Bool) async throws {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !test() && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    guard test() else { throw NSError(domain: "Antigravity menu timed out at line \(line)", code: 1) }
}
