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
    // Enable background polling inside this test fixture (manual-only is now the default).
    preferences.set(false, forKey: "antigravityManualRefreshOnly")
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
    let suite = UUID().uuidString
    let freshPreferences = UserDefaults(suiteName: suite)!
    defer { freshPreferences.removePersistentDomain(forName: suite) }
    let menu = MenuApp(antigravityProvider: provider, preferences: freshPreferences)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    let fixture = PopoverFixture(host: menu.panelHost)
    defer { fixture.close() }
    fixture.sendKey("3")
    try await waitForMenu { fixture.moreButtonFrame != nil && menu.antigravityRefreshTask == nil }
    assert(menu.panelModel.data.quickSwitchChoices(for: .antigravity).isEmpty)

    // Manual-only mode is the default: automatic poll skips until background polling is enabled.
    let autoPollTitle = "Antigravity 后台轮询（每 15 分钟）"
    assert(menu.antigravityManualRefreshOnly)
    assert(menu.buildSettingsMenu().item(withTitle: autoPollTitle)?.state == .off)
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == nil)

    // Explicit Cmd+R manual refresh works in default manual-only mode.
    fixture.sendKey("r")
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.snapshot != nil }
    let firstFetch = menu.antigravityState?.snapshot?.fetchedAt
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\n")

    // Subsequent automatic poll still skips while manual-only is active.
    quotaClock.advance(35)
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(menu.antigravityState?.snapshot?.fetchedAt == firstFetch)
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\n")

    // Enabling background polling flips the menu checkmark and allows automatic polling.
    menu.toggleAntigravityManualRefreshOnly()
    assert(!freshPreferences.bool(forKey: "antigravityManualRefreshOnly"))
    assert(menu.buildSettingsMenu().item(withTitle: autoPollTitle)?.state == .on)
    quotaClock.advance(35)
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && (try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\nusage\n" }
    menu.toggleAntigravityManualRefreshOnly()
    assert(menu.antigravityManualRefreshOnly)

    // Verify 403 restriction pauses automatic refreshes until manual recovery succeeds.
    try Data("1".utf8).write(to: failRestricted)
    quotaClock.advance(35)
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
    try await checkAdaptiveSingleAndMultiAntigravityUI(codex: codex, snapshot: menu.antigravityState?.snapshot)
    try await checkAntigravityAccountEnrollmentIsolation(codex: codex, sampleGroups: menu.antigravityState?.snapshot?.groups ?? [])
    try await checkAntigravitySwitchDesktopRelaunch(codex: codex)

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
    // Verify adaptive single-account vs multi-account UI behavior.
    let multiSnapshot = AntigravityQuotaSnapshot(
        accountID: "p1",
        groups: menu.antigravityState?.snapshot?.groups ?? [],
        fetchedAt: quotaClock.now().addingTimeInterval(-120),
        subscriptionTier: "Google AI Pro"
    )
    let p1 = AntigravityProfileSummary(
        id: "p1", email: "personal@example.invalid", displayName: "个人 Pro",
        effectiveTitle: "个人 Pro", isCurrent: true,
        lastQuotaSnapshot: multiSnapshot, lastActiveAt: quotaClock.now()
    )
    let p2 = AntigravityProfileSummary(
        id: "p2", email: "work@example.invalid", displayName: nil,
        effectiveTitle: "work", isCurrent: false,
        lastQuotaSnapshot: multiSnapshot, lastActiveAt: quotaClock.now().addingTimeInterval(-3600)
    )
    menu.antigravityProfiles = [p1]
    menu.publishPopover()
    assert(menu.panelModel.data.quickSwitchChoices(for: .antigravity).isEmpty,
           "Single Antigravity profile hides quick-switch pill")
    assert(LimitArcWidgetSnapshot(popover: menu.panelModel.data).hasMultipleAntigravityProfiles == nil)
    assert(LimitArcWidgetSnapshot(popover: menu.panelModel.data).antigravityAccounts.first?.name == "个人 Pro")
    menu.openAccountManager()
    assert(menu.accountManagerModel?.antigravityItems.count == 1)
    assert(menu.accountManagerModel?.antigravityItems.first?.effectiveTitle == "个人 Pro")
    menu.accountManagerWindow?.close()

    menu.antigravityProfiles = [p1, p2]
    menu.publishPopover()
    let choices = menu.panelModel.data.quickSwitchChoices(for: .antigravity)
    assert(choices.map(\.title) == ["个人 Pro", "work"], "2+ profiles show quick-switch pills")
    let widgetMulti = LimitArcWidgetSnapshot(popover: menu.panelModel.data)
    assert(widgetMulti.hasMultipleAntigravityProfiles == true && widgetMulti.antigravityAccounts.first?.name == "个人 Pro")
    menu.openAccountManager()
    assert(menu.accountManagerModel?.antigravityItems.count == 2)
    assert(menu.accountManagerModel?.antigravityItems[0].isCurrent == true && menu.accountManagerModel?.antigravityItems[0].canRemove == false)
    assert(menu.accountManagerModel?.antigravityItems[1].isCurrent == false && menu.accountManagerModel?.antigravityItems[1].canRemove == true)
    assert(menu.accountManagerModel?.antigravityItems[1].quotaSummary.contains("缓存") == true)
    menu.accountManagerWindow?.close()

    print("Antigravity single-session checks passed: manual-only mode, 403 restriction recovery, tierless display, and wake controls.")
}

@MainActor private func checkAntigravityAccountEnrollmentIsolation(
    codex: Snapshot,
    sampleGroups: [AntigravityQuotaGroup]
) async throws {
    final class MockUIKeychain: AntigravityKeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        var stored: String?
        init(stored: String?) { self.stored = stored }
        func readCredential() throws -> String? { lock.withLock { stored } }
        func writeCredential(_ blob: String) throws { lock.withLock { stored = blob } }
    }
    func b64url(_ dict: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    func makeBlob(token: String, sub: String, email: String) -> String {
        let jwt = "\(b64url(["alg": "RS256", "typ": "JWT"])).\(b64url(["sub": sub, "email": email])).sig"
        let payload: [String: Any] = ["refresh_token": token, "access_token": "at-\(token)", "id_token": jwt]
        return String(decoding: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
    }

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("limitArc-ui-agy-iso-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let blob1 = makeBlob(token: "rt-ui-1", sub: "sub-ui-1", email: "ui-one@example.invalid")
    let blob2 = makeBlob(token: "rt-ui-2", sub: "sub-ui-2", email: "ui-two@example.invalid")
    let keychain = MockUIKeychain(stored: blob1)
    let store = AntigravityAccountStore(
        rootURL: temp,
        keychain: keychain,
        appStorageURLs: [],
        appSupportDirs: [],
        geminiDir: temp.appendingPathComponent("gemini")
    )
    let cacheURL = temp.appendingPathComponent("current.json")
    let now = Date()
    let snap1 = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: sampleGroups,
        fetchedAt: now,
        subscriptionTier: "Google AI Pro"
    )
    try writePrivateAntigravityFile(JSONEncoder().encode(snap1), to: cacheURL)
    let provider = GoogleAntigravityQuotaProvider(
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID
    )

    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let menu = MenuApp(antigravityProvider: provider, antigravityStore: store, preferences: prefs)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    let syncedFirst = await menu.syncCurrentAntigravityProfile(enrollIfMissing: true)
    assert(syncedFirst && menu.antigravityProfiles.count == 1)
    let id1 = menu.antigravityProfiles[0].id
    assert(menu.antigravityProfiles[0].lastQuotaSnapshot?.profileID == id1)

    // Externally sign into account 2 and invoke enrollCurrentAntigravity: account 1's snapshot must NOT leak to account 2.
    keychain.stored = blob2
    menu.enrollCurrentAntigravity()
    try await waitForMenu { menu.antigravityProfiles.count == 2 }
    assert(menu.antigravityState?.snapshot == nil, "New account 2 must not inherit account 1's active snapshot")
    let p1After = menu.antigravityProfiles.first { $0.id == id1 }!
    let p2After = menu.antigravityProfiles.first { $0.id != id1 }!
    assert(p1After.lastQuotaSnapshot?.profileID == id1)
    assert(p2After.lastQuotaSnapshot == nil, "Enrolling account 2 must leave its lastQuotaSnapshot nil")

    // Give account 2 its own distinct snapshot, then externally switch back to account 1.
    let snap2 = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: [],
        fetchedAt: now.addingTimeInterval(60),
        profileID: p2After.id
    )
    try store.recordQuota(snap2, forProfileID: p2After.id)
    _ = await provider.replaceActiveContext(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: p2After.id,
        cachedSnapshot: snap2,
        requestGuard: nil
    )
    menu.antigravityState = await provider.state()
    menu.antigravityProfiles = store.summaries()

    keychain.stored = blob1
    let switchedBack = await menu.syncCurrentAntigravityProfile(enrollIfMissing: true)
    assert(switchedBack)
    assert(menu.antigravityState?.snapshot?.profileID == id1)
    assert(menu.antigravityState?.snapshot?.groups.count == sampleGroups.count)
    let stored2 = store.summaries().first { $0.id == p2After.id }!
    assert(stored2.lastQuotaSnapshot?.groups.isEmpty == true && stored2.lastQuotaSnapshot?.profileID == p2After.id)
    print("Antigravity account enrollment & external-switch isolation UI checks passed.")
}

@MainActor private func checkAntigravitySwitchDesktopRelaunch(codex: Snapshot) async throws {
    final class MockSwitchKeychain: AntigravityKeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        var stored: String?
        init(stored: String?) { self.stored = stored }
        func readCredential() throws -> String? { lock.withLock { stored } }
        func writeCredential(_ blob: String) throws { lock.withLock { stored = blob } }
    }
    final class MockDesktopState: @unchecked Sendable {
        var bundleURL: URL?
        var running = false
        var terminateCalls = 0
        var openCalls: [URL?] = []
        var openResult = true
        var stayRunningAfterTerminate = false
        var nextAction: AntigravityDesktopSwitchAction = .cancel
        var errors: [(title: String, details: String)] = []

        func makeHooks() -> AntigravityDesktopSwitchHooks {
            AntigravityDesktopSwitchHooks(
                runningDesktopBundleURLs: { [weak self] in
                    guard let self, self.running else { return [] }
                    return [self.bundleURL]
                },
                confirmRunningDesktop: { [weak self] _ in
                    self?.nextAction ?? .cancel
                },
                terminateRunningDesktop: { [weak self] in
                    guard let self else { return }
                    self.terminateCalls += 1
                    if !self.stayRunningAfterTerminate {
                        self.running = false
                    }
                },
                isDesktopRunning: { [weak self] in
                    self?.running ?? false
                },
                openDesktop: { [weak self] url in
                    guard let self else { return false }
                    self.openCalls.append(url)
                    if self.openResult { self.running = true }
                    return self.openResult
                },
                isCLIRunning: { false },
                reportError: { [weak self] _, title, details, _ in
                    self?.errors.append((title, details))
                },
                exitTimeout: 0.06,
                pollInterval: .milliseconds(10),
                relaunchDelay: .milliseconds(10)
            )
        }
    }
    func b64url(_ dict: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    func makeBlob(token: String, sub: String, email: String) -> String {
        let jwt = "\(b64url(["alg": "RS256", "typ": "JWT"])).\(b64url(["sub": sub, "email": email])).sig"
        let payload: [String: Any] = ["refresh_token": token, "access_token": "at-\(token)", "id_token": jwt]
        return String(decoding: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
    }

    // 1. Alert buttons & response mapping
    let alert = MenuApp.antigravityRunningDesktopAlert(targetTitle: "美--jio")
    assert(alert.buttons.map(\.title) == ["切换并重启桌面端", "仅退出并切换", "取消"])
    assert(alert.buttons[2].keyEquivalent == "\u{1b}")
    assert(AntigravityDesktopSwitchAction.fromAlertResponse(.alertFirstButtonReturn) == .switchAndRelaunch)
    assert(AntigravityDesktopSwitchAction.fromAlertResponse(.alertSecondButtonReturn) == .switchOnly)
    assert(AntigravityDesktopSwitchAction.fromAlertResponse(.alertThirdButtonReturn) == .cancel)

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("limitArc-ui-agy-relaunch-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let blobA = makeBlob(token: "rt-relaunch-a", sub: "sub-relaunch-a", email: "relaunch-a@example.invalid")
    let blobB = makeBlob(token: "rt-relaunch-b", sub: "sub-relaunch-b", email: "relaunch-b@example.invalid")
    let keychain = MockSwitchKeychain(stored: blobB)
    let store = AntigravityAccountStore(
        rootURL: temp,
        keychain: keychain,
        appStorageURLs: [],
        appSupportDirs: [],
        geminiDir: temp.appendingPathComponent("gemini")
    )
    let regB = try store.syncCurrentFromKeychain(enrollIfMissing: true)
    let idB = regB.registry.activeProfileID!
    keychain.stored = blobA
    let regA = try store.syncCurrentFromKeychain(enrollIfMissing: true)
    let idA = regA.registry.activeProfileID!

    let provider = GoogleAntigravityQuotaProvider(
        cacheURL: temp.appendingPathComponent("current.json"),
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: idA
    )
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let menu = MenuApp(antigravityProvider: provider, antigravityStore: store, preferences: prefs)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }
    menu.antigravityProfiles = store.summaries()

    let desktopURL = temp.appendingPathComponent("CustomAntigravity.app")
    let state = MockDesktopState()
    state.bundleURL = desktopURL

    // 2. Cancel does not terminate or switch
    state.running = true
    state.nextAction = .cancel
    let cancelledTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(cancelledTask == nil)
    assert(state.terminateCalls == 0 && state.openCalls.isEmpty)
    assert(store.activeProfile()?.id == idA && keychain.stored == blobA)

    // 3. Switch & relaunch terminates, switches Keychain, and relaunches captured bundle URL
    state.nextAction = .switchAndRelaunch
    let relaunchTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(relaunchTask != nil)
    await relaunchTask?.value
    assert(state.terminateCalls == 1)
    assert(state.openCalls == [desktopURL])
    assert(state.running == true)
    assert(store.activeProfile()?.id == idB && keychain.stored == blobB)
    assert(menu.agyFeedbackMessage?.contains("并重启桌面端") == true)
    assert(state.errors.isEmpty)

    // 4. Exit timeout aborts switch cleanly without touching Keychain or active profile
    state.running = true
    state.stayRunningAfterTerminate = true
    state.nextAction = .switchAndRelaunch
    let timeoutTask = menu.performAntigravityAccountSwitch(idA, fromManager: false, hooks: state.makeHooks())
    assert(timeoutTask != nil)
    await timeoutTask?.value
    assert(state.terminateCalls == 2)
    assert(state.openCalls.count == 1, "Timed-out desktop exit must not relaunch or switch")
    assert(store.activeProfile()?.id == idB && keychain.stored == blobB)
    assert(state.errors.count == 1 && state.errors[0].title == "Antigravity 桌面端尚未退出")

    // 5. Switch only terminates desktop, switches profile, and does NOT relaunch
    state.stayRunningAfterTerminate = false
    state.running = true
    state.nextAction = .switchOnly
    let switchOnlyTask = menu.performAntigravityAccountSwitch(idA, fromManager: false, hooks: state.makeHooks())
    assert(switchOnlyTask != nil)
    await switchOnlyTask?.value
    assert(state.terminateCalls == 3)
    assert(state.openCalls.count == 1, "Switch-only must not relaunch desktop")
    assert(state.running == false)
    assert(store.activeProfile()?.id == idA && keychain.stored == blobA)
    assert(menu.agyFeedbackMessage?.contains("并重启桌面端") == false)

    // 6. Relaunch failure keeps profile switched and reports error
    state.running = true
    state.openResult = false
    state.nextAction = .switchAndRelaunch
    let failRelaunchTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(failRelaunchTask != nil)
    await failRelaunchTask?.value
    assert(state.openCalls.count == 2)
    assert(store.activeProfile()?.id == idB && keychain.stored == blobB)
    assert(state.errors.count == 2 && state.errors[1].title == "账号已切换，但无法重启 Antigravity 桌面端")

    print("Antigravity desktop relaunch switch checks passed.")
}

@MainActor private func checkAdaptiveSingleAndMultiAntigravityUI(codex: Snapshot, snapshot: AntigravityQuotaSnapshot?) async throws {
    let model = PopoverViewModel()
    model.data.snapshot = codex
    model.data.antigravityAvailable = true
    let now = Date()
    let snap = snapshot ?? AntigravityQuotaSnapshot(accountID: "p1", groups: [], fetchedAt: now)
    model.data.antigravityState = AntigravityQuotaState(status: .success, snapshot: snap, isStale: false, lastError: nil, retryAt: nil)

    let p1 = AntigravityProfileSummary(id: "p1", email: "personal@example.invalid", displayName: "个人",
                                       effectiveTitle: "个人", isCurrent: true, lastQuotaSnapshot: snap, lastActiveAt: now)
    let p2 = AntigravityProfileSummary(id: "p2", email: "work@example.invalid", displayName: "工作",
                                       effectiveTitle: "工作", isCurrent: false, lastQuotaSnapshot: snap, lastActiveAt: now)
    model.data.antigravityProfiles = [p1]
    model.select(.antigravity)
    let fixture = PopoverFixture(host: PopoverHost(model: model, visibleFrame: { NSRect(x: 0, y: 0, width: 1280, height: 900) }))
    defer { fixture.close() }
    try await waitForMenu { fixture.scrollView?.documentView?.bounds.height ?? 0 > 120 }
    let singleHeight = fixture.scrollView!.documentView!.bounds.height
    assert(fixture.quickSwitch == nil, "Single profile keeps top bar free of quick-switch pill")

    model.data.antigravityProfiles = [p1, p2]
    try await waitForMenu { fixture.quickSwitch != nil && (fixture.scrollView?.documentView?.bounds.height ?? 0) > singleHeight + 30 }
    var triggeredID: String?
    model.onAction = { action in
        if case .selectAntigravityAccount(let id) = action { triggeredID = id }
    }
    model.onAction(.selectAntigravityAccount("p2"))
    assert(triggeredID == "p2")
    print("Antigravity adaptive single/multi-account UI checks passed.")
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
