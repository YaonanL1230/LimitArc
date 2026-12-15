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
        print('1.5.22')
        sys.exit(0)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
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

    assert(menu.antigravityPollMinutes == 15)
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
        clock.advance(900)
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
    try await checkLegacyCLICacheAndScreenLockGuards(codex: codex)
    try await checkAntigravitySwitchFailureResumesPolling(codex: codex)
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
        print('1.5.22')
        sys.exit(0)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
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
    assert(menu.antigravityManualRefreshOnly)
    menu.openSettings(section: .general)
    let settings = menu.accountManagerModel!
    assert(!settings.antigravityAutoPoll && settings.antigravityPollMinutes == 15)
    menu.scheduleCodexPollTimer()
    let originalTimer = menu.codexPollTimer!
    assert(settings.codexPollSeconds == 30 && originalTimer.timeInterval == 30)
    settings.onSetCodexPollSeconds?(137)
    assert(!originalTimer.isValid && menu.codexPollTimer?.timeInterval == 137)
    settings.onSetCodexPollSeconds?(0)
    assert(settings.codexPollSeconds == 137)
    defer { menu.codexPollTimer?.invalidate() }
    settings.onSetAntigravityPollMinutes?(5)
    assert(settings.antigravityPollMinutes == 5 && menu.antigravityManualRefreshOnly)
    assert(menu.nextScheduledAntigravityPollDate == nil)
    let reopened = MenuApp(preferences: freshPreferences)
    assert(reopened.codexPollSeconds == 137 && reopened.antigravityPollMinutes == 5 && reopened.antigravityManualRefreshOnly)
    menu.accountManagerWindow?.close()
    fixture.show()
    try await waitForMenu { fixture.host.popover.isShown && fixture.moreButtonFrame != nil }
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

    // Enabling background polling flips the settings toggle and allows automatic polling.
    menu.setAntigravityAutoPoll(true)
    assert(!freshPreferences.bool(forKey: "antigravityManualRefreshOnly"))
    assert(menu.accountManagerModel?.antigravityAutoPoll == true)
    try await waitForMenu { menu.nextScheduledAntigravityPollDate == firstFetch?.addingTimeInterval(5 * 60) }
    settings.onSetAntigravityPollMinutes?(31)
    try await waitForMenu { menu.nextScheduledAntigravityPollDate == firstFetch?.addingTimeInterval(31 * 60) }
    settings.onSetAntigravityPollMinutes?(2)
    settings.onSetAntigravityPollMinutes?(-1)
    try await waitForMenu { menu.nextScheduledAntigravityPollDate == firstFetch?.addingTimeInterval(2 * 60) }
    assert(settings.codexPollSeconds == 137 && settings.antigravityPollMinutes == 2)
    quotaClock.advance(84) // 35 seconds already elapsed since the manual reading.
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert((try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\n")
    quotaClock.advance(1)
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && (try? String(contentsOf: callsFile, encoding: .utf8)) == "usage\nusage\n" }
    menu.setAntigravityAutoPoll(false)
    assert(menu.antigravityManualRefreshOnly)

    // Verify 403 restriction pauses automatic refreshes until manual recovery succeeds.
    try Data("1".utf8).write(to: failRestricted)
    quotaClock.advance(35)
    fixture.sendKey("r")
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.lastError == .providerRestricted }
    assert(AntigravityQuotaPresentation(state: menu.antigravityState, isRefreshing: false)
        .connectionStatus.text == "服务商限制 · 自动请求已暂停")

    try await waitForMenu { fixture.moreButtonFrame != nil }
    fixture.chooseMoreItem("设置…")
    try await waitForMenu { menu.accountManagerWindow?.isVisible == true }
    let manager = menu.accountManagerModel!
    manager.selectedSection = .accounts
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

    // Only usable, account-bound snapshots supply the subscription name.
    let proSnapshot = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: menu.antigravityState?.snapshot?.groups ?? [],
        fetchedAt: quotaClock.now(),
        subscriptionTier: "Google AI Pro"
    )
    let proState = AntigravityQuotaState(status: .success, snapshot: proSnapshot, isStale: false, lastError: nil, retryAt: nil)
    assert(AntigravityQuotaPresentation(state: proState, isRefreshing: false).subscriptionTierLabel == "Pro")
    let signedOut = AntigravityQuotaState(status: .authenticationRequired, snapshot: proSnapshot, isStale: true,
                                          lastError: .authenticationRequired, retryAt: nil)
    assert(AntigravityQuotaPresentation(state: signedOut, isRefreshing: false).subscriptionTierLabel == nil)
    for tier in ["Google AI Pro", "Google AI Ultra"] {
        var cached = proSnapshot
        cached.subscriptionTier = tier
        let timedOut = AntigravityQuotaState(status: .stale, snapshot: cached, isStale: true,
                                             lastError: .timedOut, retryAt: nil)
        assert(timedOut.usableSnapshot != nil)
        assert(AntigravityQuotaPresentation(state: timedOut, isRefreshing: false).subscriptionTierLabel == nil)
    }
    assert(AntigravityQuotaPresentation.formattedTierLabel("Google AI Ultra") == "Ultra")
    assert(AntigravityQuotaPresentation.formattedTierLabel("free") == "Free")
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
    menu.syncAccountManagerModel()
    assert(menu.accountManagerModel?.canRunManualAntigravityWake == true)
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
    assert(menu.accountManagerModel?.antigravityItems[1].quotaSummary.contains("上次刷新") == true)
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
        private(set) var reads = 0
        init(stored: String?) { self.stored = stored }
        func readCredential() throws -> String? {
            precondition(!Thread.isMainThread, "Enrollment must read the Keychain off the UI thread")
            return lock.withLock { reads += 1; return stored }
        }
        func quotaLoginRevision() -> String? { lock.withLock { stored == nil ? nil : revision } }
        var revision = "login-1"
        func removeCredential() throws { lock.withLock { stored = nil } }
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
        subscriptionTier: "Google AI Pro",
        loginRevision: "login-1"
    )
    try writePrivateAntigravityFile(JSONEncoder().encode(snap1), to: cacheURL)
    let provider = GoogleAntigravityQuotaProvider(
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileCacheDirectory: store.quotaCacheDirectory,
        loginRevision: { keychain.quotaLoginRevision() },
        reader: { .init(groups: sampleGroups) }
    )

    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let menu = MenuApp(antigravityProvider: provider, antigravityStore: store, preferences: prefs)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    menu.enrollCurrentAntigravity()
    try await waitForMenu { menu.antigravityProfiles.count == 1 && menu.antigravityState?.snapshot?.profileID != nil }
    let id1 = menu.antigravityProfiles[0].id
    assert(menu.antigravityProfiles[0].lastQuotaSnapshot?.profileID == id1)

    // Externally sign into account 2 and invoke enrollCurrentAntigravity: account 1's snapshot must NOT leak to account 2.
    keychain.stored = blob2
    keychain.revision = "login-2"
    menu.enrollCurrentAntigravity()
    try await waitForMenu { menu.antigravityProfiles.count == 2 && menu.antigravityState?.snapshot == nil }
    assert(menu.antigravityState?.snapshot == nil, "New account 2 must not inherit account 1's active snapshot")
    let p1After = menu.antigravityProfiles.first { $0.id == id1 }!
    let p2After = menu.antigravityProfiles.first { $0.id != id1 }!
    assert(p1After.lastQuotaSnapshot?.profileID == id1)
    assert(p2After.lastQuotaSnapshot == nil, "Enrolling account 2 must leave its lastQuotaSnapshot nil")

    let readsBefore = keychain.reads
    menu.refreshAntigravityQuota(force: true)
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(keychain.reads == readsBefore, "Refreshing quota does not read credentials")
    assert(menu.antigravityState?.snapshot?.profileID == p2After.id)
    assert((try! store.summaries()).first { $0.id == p2After.id }?.lastQuotaSnapshot?.groups == sampleGroups)

    keychain.stored = blob1
    keychain.revision = "login-3"
    menu.enrollCurrentAntigravity()
    try await waitForMenu { menu.antigravityState?.snapshot?.profileID == id1 }
    assert(menu.antigravityState?.snapshot?.profileID == id1)
    assert(menu.antigravityState?.snapshot?.groups.count == sampleGroups.count)
    let stored2 = try store.summaries().first { $0.id == p2After.id }!
    assert(stored2.lastQuotaSnapshot?.groups == sampleGroups && stored2.lastQuotaSnapshot?.profileID == p2After.id)
    // Removing the final profile clears the current provider context and its on-disk history.
    await menu.performAntigravityRemoval(p2After.id, store: store, fromManager: true)
    let lastProfile = menu.antigravityProfiles[0]
    let lastCache = store.quotaCacheDirectory.appendingPathComponent(antigravityHexFilename(for: lastProfile.id))
    menu.refreshAntigravityQuota(force: true)
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(FileManager.default.fileExists(atPath: lastCache.path))
    await menu.performAntigravityRemoval(lastProfile.id, store: store, fromManager: true)
    assert(menu.antigravityProfiles.isEmpty && menu.antigravityState?.snapshot == nil)
    menu.refreshAntigravityQuota(force: true)
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(menu.antigravityState?.snapshot?.isUnlinked == true)
    assert(!FileManager.default.fileExists(atPath: lastCache.path))
    print("Antigravity account enrollment & external-switch isolation UI checks passed.")
}

@MainActor private func checkAntigravitySwitchDesktopRelaunch(codex: Snapshot) async throws {
    final class MockSwitchKeychain: AntigravityKeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        var stored: String?
        private var revision = 0
        private var quotaReadCount = 0
        var quotaReads: Int { lock.withLock { quotaReadCount } }
        private(set) var reads = 0
        init(stored: String?) { self.stored = stored }
        func readCredential() throws -> String? {
            lock.withLock { reads += 1; return stored }
        }
        func removeCredential() throws { lock.withLock { stored = nil } }
        func writeCredential(_ blob: String) throws {
            lock.withLock {
                stored = blob
                revision += 1
            }
        }
        func quotaLoginRevision() -> String? { lock.withLock { "login-\(revision)" } }
        func quotaIdentity(firstAccount: String) -> String {
            lock.withLock {
                quotaReadCount += 1
                if quotaReadCount == 1 { revision += 1 }
                return stored == firstAccount ? "first-cli-identity" : "second-cli-identity"
            }
        }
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

    let groups = try AntigravityUsageJSON.parse(Data(agyFixture.utf8))
    let provider = GoogleAntigravityQuotaProvider(
        cacheURL: temp.appendingPathComponent("current.json"),
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: idA,
        profileCacheDirectory: store.quotaCacheDirectory,
        loginRevision: { keychain.quotaLoginRevision() },
        verifiedLoginRevision: regA.registry.activeLoginRevision,
        trackCLIIdentity: true,
        reader: { .init(groups: groups, cliIdentity: keychain.quotaIdentity(firstAccount: blobA)) }
    )
    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let menu = MenuApp(antigravityProvider: provider, antigravityStore: store, preferences: prefs)
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }
    menu.antigravityProfiles = try store.summaries()

    let desktopURL = temp.appendingPathComponent("CustomAntigravity.app")
    let state = MockDesktopState()
    state.bundleURL = desktopURL

    // 2. Cancel does not terminate or switch
    state.running = true
    state.nextAction = .cancel
    let cancelledTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(cancelledTask == nil)
    assert(state.terminateCalls == 0 && state.openCalls.isEmpty)
    assert((try! store.activeProfile())?.id == idA && keychain.stored == blobA)

    // 3. Switch & relaunch terminates, switches Keychain, and relaunches captured bundle URL
    state.nextAction = .switchAndRelaunch
    let credentialReadsBeforeSwitch = keychain.reads
    let relaunchTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(relaunchTask != nil)
    await relaunchTask?.value
    assert(state.terminateCalls == 1)
    assert(state.openCalls == [desktopURL])
    assert(state.running == true)
    assert((try! store.activeProfile())?.id == idB && keychain.stored == blobB)
    assert(menu.agyFeedbackMessage?.contains("并重启桌面端") == true)
    assert(state.errors.isEmpty)

    // The first read renews the switched account before a stable CLI identity exists.
    // The switch verifies the new credential and takes one fresh reading without showing an enrollment action.
    assert(keychain.quotaReads == 2)
    assert(keychain.reads == credentialReadsBeforeSwitch + 3)
    let cliReading = menu.antigravityState?.snapshot
    assert(cliReading?.profileID == idB && cliReading?.cliIdentity == "second-cli-identity")
    let displayed = menu.panelModel.data.antigravityProfiles
    assert(Set(displayed.map(\.id)) == Set([idA, idB]) && displayed.filter(\.isCurrent).map(\.id) == [idB])
    assert(menu.panelModel.data.quickSwitchChoices(for: .antigravity).filter(\.current).map(\.id) == ["quick-agy-\(idB)"])
    let manager = AccountManagerModel()
    menu.accountManagerModel = manager
    menu.syncAccountManagerModel()
    assert(manager.antigravityItems.filter(\.isCurrent).map(\.id) == [idB])
    assert((try! store.summaries()).first { $0.id == idB }?.lastQuotaSnapshot?.groups == groups)
    assert(manager.antigravityItems.first(where: \.isCurrent)?.quotaSummary.contains("Gemini 5h") == true)
    assert(!menu.panelModel.data.canEnrollAntigravity)

    // 4. Exit timeout aborts switch cleanly without touching Keychain or active profile
    state.running = true
    state.stayRunningAfterTerminate = true
    state.nextAction = .switchAndRelaunch
    let timeoutTask = menu.performAntigravityAccountSwitch(idA, fromManager: false, hooks: state.makeHooks())
    assert(timeoutTask != nil)
    await timeoutTask?.value
    assert(state.terminateCalls == 2)
    assert(state.openCalls.count == 1, "Timed-out desktop exit must not relaunch or switch")
    assert((try! store.activeProfile())?.id == idB && keychain.stored == blobB)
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
    assert((try! store.activeProfile())?.id == idA && keychain.stored == blobA)
    let savedB = try store.summaries().first { $0.id == idB }?.lastQuotaSnapshot
    assert(savedB?.groups == cliReading?.groups && savedB?.profileID == idB)
    assert(keychain.quotaReads == 3 && menu.antigravityState?.snapshot?.profileID == idA)
    assert(menu.agyFeedbackMessage?.contains("并重启桌面端") == false)

    // 6. Relaunch failure keeps profile switched and reports error
    state.running = true
    state.openResult = false
    state.nextAction = .switchAndRelaunch
    let failRelaunchTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: state.makeHooks())
    assert(failRelaunchTask != nil)
    await failRelaunchTask?.value
    assert(state.openCalls.count == 2)
    assert((try! store.activeProfile())?.id == idB && keychain.stored == blobB)
    assert(state.errors.count == 2 && state.errors[1].title == "账号已切换，但无法重启 Antigravity 桌面端")
    assert(keychain.quotaReads == 3 && menu.antigravityState?.snapshot?.profileID == idB,
           "An account that already has a stable identity can use its verified cached quota on switch")

    // A login change outside LimitArc leaves the registry pointing at B until a switch or enrollment.
    try keychain.writeCredential(blobA)
    menu.refreshAntigravityQuota(force: true)
    try await waitForMenu { menu.antigravityRefreshTask == nil }
    assert(menu.antigravityState?.usableSnapshot?.isUnlinked == true)
    assert(!manager.antigravityItems.contains(where: \.isCurrent) && manager.activeAntigravityTitle == nil)
    assert(!menu.panelModel.data.quickSwitchChoices(for: .antigravity).contains(where: \.current))
    state.running = false
    let switchBack = menu.performAntigravityAccountSwitch(idB, hooks: state.makeHooks())
    assert(switchBack != nil)
    await switchBack?.value
    assert(keychain.stored == blobB && manager.antigravityItems.first(where: \.isCurrent)?.id == idB)

    print("Antigravity desktop relaunch switch checks passed.")
}

@MainActor private func checkAdaptiveSingleAndMultiAntigravityUI(codex: Snapshot, snapshot: AntigravityQuotaSnapshot?) async throws {
    let model = PopoverViewModel()
    model.data.snapshot = codex
    model.data.antigravityAvailable = true
    let now = Date()
    let personalEmail = "personal@example.invalid"
    let workEmail = "work@example.invalid"
    var snap = AntigravityQuotaSnapshot(accountID: "current", groups: snapshot?.groups ?? [], fetchedAt: now,
                                       profileID: "p1", loginRevision: "login-1")
    snap.accountEmail = personalEmail
    var savedWork = snap
    savedWork.profileID = "p2"
    savedWork.loginRevision = "login-2"
    savedWork.accountEmail = workEmail
    model.data.antigravityState = AntigravityQuotaState(status: .success, snapshot: snap, isStale: false, lastError: nil, retryAt: nil)

    let p1 = AntigravityProfileSummary(id: "p1", email: nil, displayName: "个人",
                                       effectiveTitle: "个人", isCurrent: true, lastQuotaSnapshot: nil, lastActiveAt: now)
    let p2 = AntigravityProfileSummary(id: "p2", email: nil, displayName: "工作",
                                       effectiveTitle: "工作", isCurrent: false, lastQuotaSnapshot: savedWork, lastActiveAt: now)
    var triggeredID: String?
    model.onAction = { action in
        if case .selectAntigravityAccount(let id) = action { triggeredID = id }
    }
    model.data.antigravityProfiles = [p1]
    model.select(.antigravity)
    let fixture = PopoverFixture(host: PopoverHost(model: model, visibleFrame: { NSRect(x: 0, y: 0, width: 1280, height: 900) }))
    defer { fixture.close() }
    try await waitForMenu { fixture.scrollView?.documentView?.bounds.height ?? 0 > 70 }
    let singleHeight = fixture.scrollView!.documentView!.bounds.height
    assert(fixture.quickSwitch == nil, "Single profile keeps top bar free of quick-switch pill")
    try fixture.checkEmailHover(personalEmail, x: 330, fromTop: fixture.contentTop + singleHeight / 2)

    model.data.antigravityProfiles = [p1, p2]
    try await waitForMenu { fixture.quickSwitch != nil && (fixture.scrollView?.documentView?.bounds.height ?? 0) > singleHeight + 30 }
    let workCardCenter = fixture.contentTop + fixture.scrollView!.documentView!.bounds.height - singleHeight / 2
    try fixture.checkEmailHover(workEmail, x: 330, fromTop: workCardCenter)
    let strip = fixture.quickSwitch!
    let stripCenter = fixture.view.bounds.maxY - fixture.view.convert(strip.bounds, from: strip).midY
    try fixture.checkEmailHover(workEmail, fromTop: stripCenter)
    fixture.clickQuickSwitch(accountEmail: workEmail)
    assert(triggeredID == "p2")

    // A CLI login outside the enrolled profiles supplies only its own card's email.
    let externalEmail = "external@example.invalid"
    var external = snap
    external.profileID = nil
    external.loginRevision = "external-login"
    external.accountEmail = externalEmail
    model.data.antigravityState = AntigravityQuotaState(status: .success, snapshot: external, isStale: false, lastError: nil, retryAt: nil)
    try await waitForMenu { fixture.emailTarget(externalEmail, x: 330, fromTop: fixture.contentTop + 40) != nil }
    try fixture.checkEmailHover(externalEmail, x: 330, fromTop: fixture.contentTop + 40)
    let choices = model.data.quickSwitchChoices(for: .antigravity)
    assert(choices.map(\.helpContainsEmail) == [false, true] && choices.last?.help == workEmail,
           "An unlinked email must not leak into another profile's switch target")

    model.data.antigravityProfiles = []
    model.select(.overview)
    try await waitForMenu {
        guard fixture.quickSwitch == nil, let height = fixture.scrollView?.documentView?.bounds.height else { return false }
        return fixture.emailTarget(externalEmail, x: 330, fromTop: fixture.contentTop + height - 18) != nil
    }
    let lastRow = fixture.contentTop + fixture.scrollView!.documentView!.bounds.height - 18
    try fixture.checkEmailHover(externalEmail, x: 330, fromTop: lastRow)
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
        return fixture.view.bounds.width == 368 && height() > 70 && scroll.documentVisibleRect.height >= height() - 1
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
    try await waitForMenu { fixture.view.bounds.width == 303 && height() > 70 }
    assert(abs(documentHeight - height()) < 1, "The reset labels and percentages fit on their individual rows at 303 pt")
    try savePopoverPreview(fixture.view, as: "Antigravity-Quotas-Narrow")
    model.data.antigravityState = state(gemini: 0.99, claude: 0.91)
    try await Task.sleep(for: .milliseconds(80))
    assert(abs(documentHeight - height()) < 1, "100% and 99% occupy the same rendered line height")
    model.data.antigravityState = state(gemini: 1, claude: 1)
    try await Task.sleep(for: .milliseconds(80))
    assert(abs(documentHeight - height()) < 1, "Full quota does not hide a row's reset time")
    // A weekly-only response should render a single quota row even if an empty second pool is present.
    let sparseGroups = groups.map { group in
        let weeklyBuckets = group.buckets.filter { group.id == groups[0].id && $0.window == "weekly" }
        return AntigravityQuotaGroup(id: group.id, name: group.name, description: nil, buckets: weeklyBuckets)
    }
    model.data.antigravityState = .init(status: .success, snapshot: .init(groups: sparseGroups, fetchedAt: fetchedAt),
                                        isStale: false, lastError: nil, retryAt: nil)
    try await waitForMenu { height() > 30 && height() < documentHeight - 15 }
    let weeklyOnly = model.data.antigravityQuota(.gemini, now: fetchedAt)
    assert(weeklyOnly.reportedPeriods == [.weekly] && weeklyOnly.reportedSummary == "每周 45%")
    assert(model.data.antigravityQuota(.claudeGPT, now: fetchedAt).readings.isEmpty)
    let otherID = AntigravityQuotaGroup.ID(name: "Another model", occurrence: 0)
    let monthly = AntigravityQuotaBucket(id: .init(group: otherID, bucketID: "monthly", occurrence: 0),
                                        name: nil, window: "monthly", remainingFraction: 0.07, resetTime: nil)
    let other = AntigravityQuotaGroup(id: otherID, name: otherID.name, description: nil, buckets: [monthly])
    model.data.antigravityState = .init(status: .success, snapshot: .init(groups: sparseGroups + [other], fetchedAt: fetchedAt),
                                        isStale: false, lastError: nil, retryAt: nil)
    let otherQuota = PopoverQuotaPair(group: other, fetchedAt: fetchedAt, now: fetchedAt)
    assert(otherQuota.reportedPeriods.isEmpty && otherQuota.reportedSummary == "每月 7%")
    assert(abs((model.data.lowestQuota(for: .antigravity, now: fetchedAt).percent ?? 0) - 7) < 0.00001)
    try await waitForMenu { fixture.view.bounds.width == 303 && height() > documentHeight }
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

@MainActor private func checkLegacyCLICacheAndScreenLockGuards(codex: Snapshot) async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let executable = temp.appendingPathComponent("agy")
    let callsFile = temp.appendingPathComponent("calls")
    let legacyPFile = temp.appendingPathComponent("legacy_p")
    let versionFile = temp.appendingPathComponent("version")
    try agyFixture.write(to: temp.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
    try "1.5.21".write(to: versionFile, atomically: true, encoding: .utf8)
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import sys, time
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print((root / 'version').read_text().strip())
        sys.exit(0)
    if '-p' in sys.argv[1:]:
        (root / 'legacy_p').write_text('1')
        sys.exit(98)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
    with (root / 'calls').open('a') as log:
        print('usage', file=log)
    time.sleep(0.05)
    print((root / 'usage.json').read_text())
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    func callCount() -> Int {
        guard let text = try? String(contentsOf: callsFile, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    let clock = MenuTestClock()
    let cacheURL = temp.appendingPathComponent("current.json")
    let seededGroups = try AntigravityUsageJSON.parse(Data(agyFixture.utf8))
    let cachedSnap = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: seededGroups,
        fetchedAt: clock.now().addingTimeInterval(-1200)
    )
    try AntigravityQuotaCache(url: cacheURL).save(cachedSnap)

    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.set(false, forKey: "antigravityManualRefreshOnly")

    let provider = GoogleAntigravityQuotaProvider(
        executableURL: executable,
        cacheURL: cacheURL,
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        now: { clock.now() }
    )
    let menu = MenuApp(antigravityProvider: provider, preferences: prefs)
    defer { menu.invalidateAntigravityPollTimer() }
    menu.antigravityResumeDelay = 0.08
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }

    // 1. Outdated CLI (< 1.5.22): zero -p or usage calls, cached readings stay displayed with upgrade prompt.
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && menu.antigravityState?.lastError == .unsupportedVersion }
    assert(callCount() == 0 && !FileManager.default.fileExists(atPath: legacyPFile.path))
    assert(menu.antigravityState?.usableSnapshot == cachedSnap)
    let legacyPres = AntigravityQuotaPresentation(state: menu.antigravityState, isRefreshing: false)
    assert(legacyPres.connectionStatus.text == "CLI 版本不支持" && legacyPres.connectionStatus.help.contains("1.5.22"))
    let legacyCard = DesktopCardSnapshot(popover: menu.panelModel.data, now: clock.now())
    assert(legacyCard.antigravityAccounts.count == 1 && legacyCard.antigravityAccounts[0].gemini5h == 75)

    // Upgrade mock executable to 1.5.22 so subsequent polls test screen lock / wake coalescing.
    let upgradedText = try String(contentsOf: executable, encoding: .utf8) + "\n# upgraded 1.5.22\n"
    let staged = temp.appendingPathComponent("agy-upgraded")
    try upgradedText.write(to: staged, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path)
    try "1.5.22".write(to: versionFile, atomically: true, encoding: .utf8)
    _ = try FileManager.default.replaceItemAt(executable, withItemAt: staged)

    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && callCount() == 1 && menu.antigravityState?.lastError == nil }

    // 2. Zero requests while screen is locked or display is asleep, even past the 15-minute interval.
    menu.screenDidLock()
    menu.screensDidSleep()
    clock.advance(1200)
    menu.pollAntigravityQuota()
    menu.pollAntigravityQuota()
    try await Task.sleep(for: .milliseconds(120))
    assert(callCount() == 1, "Must send zero requests while screen is locked / display asleep")

    // Waking the display while still locked must still send zero requests.
    menu.screensDidWake()
    try await Task.sleep(for: .milliseconds(150))
    assert(callCount() == 1, "Display wake while screen remains locked must send zero requests")

    // 3. Coalescing multiple wake/unlock notifications + overlapping timer emits exactly ONE request.
    menu.systemDidWake()
    menu.screensDidWake()
    menu.screenDidUnlock()
    // Simulate the repeating 15m timer overlapping right before the coalesced delayed resume executes.
    menu.pollAntigravityQuota()
    try await waitForMenu { menu.antigravityRefreshTask == nil && callCount() == 2 }
    try await Task.sleep(for: .milliseconds(180))
    assert(callCount() == 2, "Overlapping unlock check and timer must send only one request")

    // 4. Unlocking BEFORE the shared 15m auto due time sends zero requests.
    menu.screenDidLock()
    menu.screensDidSleep()
    clock.advance(300)
    menu.systemDidWake()
    menu.screensDidWake()
    menu.screenDidUnlock()
    try await Task.sleep(for: .milliseconds(180))
    assert(callCount() == 2, "Unlocking before the shared 15m auto due time must send zero requests")

    // 5. Multiple wake/unlock notifications after due time coalesce into one request,
    //    and a timer firing right after shares the same due time so it does not double-send.
    menu.screenDidLock()
    menu.screensDidSleep()
    clock.advance(700) // total 1000s > 900s since call #2
    menu.systemDidWake()
    menu.screensDidWake()
    menu.screenDidUnlock()
    menu.screensDidWake()
    try await waitForMenu { menu.antigravityRefreshTask == nil && callCount() == 3 }
    menu.pollAntigravityQuota() // Timer arrives right after the coalesced unlock check finished.
    try await Task.sleep(for: .milliseconds(150))
    assert(callCount() == 3 && !FileManager.default.fileExists(atPath: legacyPFile.path),
           "Coalesced wake/unlock notifications plus adjacent timer must send only one request")

    // 6. Verify dynamic timer schedules directly from the provider's completion due date (no 15m -> 30m drift).
    try await waitForMenu { menu.nextScheduledAntigravityPollDate != nil }
    let providerDue = await provider.nextAutomaticPollDate()
    assert(menu.nextScheduledAntigravityPollDate == providerDue)
    assert(abs((menu.nextScheduledAntigravityPollInterval ?? 0) - 900) < 0.01)

    // Real wall-clock short-interval verification: a request that takes 0.08s must trigger the next automatic
    // poll after ~0.40s from completion (~0.48s total), NOT skip to 2x interval (0.80s+).
    let realTimerCalls = temp.appendingPathComponent("real_timer_calls")
    let realTimerCLI = temp.appendingPathComponent("agy-fast-timer")
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import sys, time
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('1.5.22')
        sys.exit(0)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
    with (root / 'real_timer_calls').open('a') as log:
        print(time.monotonic(), file=log)
    time.sleep(0.08)
    print((root / 'usage.json').read_text())
    """.write(to: realTimerCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: realTimerCLI.path)
    let fastProvider = GoogleAntigravityQuotaProvider(
        executableURL: realTimerCLI,
        autoRefreshInterval: 0.40
    )
    let fastMenu = MenuApp(antigravityProvider: fastProvider, preferences: prefs)
    defer { fastMenu.invalidateAntigravityPollTimer() }
    fastMenu.snapshot = codex
    fastMenu.pollAntigravityQuota()
    try await waitForMenu(timeout: 2.5) {
        ((try? String(contentsOf: realTimerCalls, encoding: .utf8))?.split(separator: "\n").count ?? 0) >= 2
    }
    let timestamps = (try String(contentsOf: realTimerCalls, encoding: .utf8))
        .split(separator: "\n").compactMap { Double($0) }
    assert(timestamps.count >= 2 && (timestamps[1] - timestamps[0]) < 0.72,
           "Dynamic timer must follow completion due date instead of skipping a full extra interval")
    fastMenu.invalidateAntigravityPollTimer()

    // 7. Startup while already locked or display asleep must send zero requests and schedule zero timers.
    assert(MenuApp.parseSessionScreenLocked(["CGSSessionScreenIsLocked": true]))
    assert(MenuApp.parseSessionScreenLocked(["CGSSessionScreenIsLocked": NSNumber(value: 1)]))
    assert(!MenuApp.parseSessionScreenLocked(["CGSSessionScreenIsLocked": false]))
    assert(!MenuApp.parseSessionScreenLocked(nil))

    let lockStartCalls = temp.appendingPathComponent("lock_start_calls")
    let lockStartPID = temp.appendingPathComponent("lock_start_pid")
    let lockStartGate = temp.appendingPathComponent("lock_start_gate")
    let lockStartCLI = temp.appendingPathComponent("agy-lock-start")
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import os, sys, time
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('1.5.22')
        sys.exit(0)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
    with (root / 'lock_start_calls').open('a') as log:
        print(os.getpid(), file=log)
    if (root / 'lock_start_gate').exists():
        (root / 'lock_start_pid').write_text(str(os.getpid()))
        time.sleep(30)
    print((root / 'usage.json').read_text())
    """.write(to: lockStartCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockStartCLI.path)

    func lockStartCount() -> Int {
        guard let text = try? String(contentsOf: lockStartCalls, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    let lockClock = MenuTestClock()
    let lockStartProvider = GoogleAntigravityQuotaProvider(executableURL: lockStartCLI, now: { lockClock.now() })
    let lockedStartup = MenuApp(
        antigravityProvider: lockStartProvider,
        preferences: prefs,
        initialScreenLocked: true
    )
    defer { lockedStartup.invalidateAntigravityPollTimer() }
    lockedStartup.antigravityResumeDelay = 0.08
    lockedStartup.snapshot = codex
    assert(lockedStartup.isAntigravityAutoPollSuspended)
    lockedStartup.pollAntigravityQuota()
    try await Task.sleep(for: .milliseconds(150))
    assert(lockStartCount() == 0 && lockedStartup.nextScheduledAntigravityPollDate == nil,
           "App launched while screen is locked must send zero requests and schedule no timer")

    // Unlocking after locked startup triggers the coalesced delayed check and performs the first poll.
    lockedStartup.screenDidUnlock()
    try await waitForMenu { lockedStartup.antigravityRefreshTask == nil && lockStartCount() == 1 }

    // Startup with display asleep also stays suspended until screensDidWake().
    let displayAsleepStartup = MenuApp(
        antigravityProvider: GoogleAntigravityQuotaProvider(executableURL: lockStartCLI, now: { lockClock.now() }),
        preferences: prefs,
        initialDisplayAsleep: true
    )
    defer { displayAsleepStartup.invalidateAntigravityPollTimer() }
    assert(displayAsleepStartup.isAntigravityAutoPollSuspended)
    displayAsleepStartup.pollAntigravityQuota()
    try await Task.sleep(for: .milliseconds(120))
    assert(lockStartCount() == 1)

    // 8. Locking immediately after queueing an automatic refresh must abort before launching the CLI.
    lockClock.advance(900)
    lockedStartup.pollAntigravityQuota()
    lockedStartup.screenDidLock() // Same MainActor turn before queued Task runs
    try await Task.sleep(for: .milliseconds(180))
    assert(lockStartCount() == 1 && lockedStartup.antigravityRefreshTask == nil && lockedStartup.nextScheduledAntigravityPollDate == nil,
           "Locking while an automatic refresh is queued must cancel it before launching agy")

    // 9. Locking while an automatic refresh is already in-flight must terminate the subprocess cleanly
    //    and leave no error so unlocking later resumes cleanly.
    try "1".write(to: lockStartGate, atomically: true, encoding: .utf8)
    lockedStartup.screenDidUnlock()
    try await waitForMenu(timeout: 5.0) { FileManager.default.fileExists(atPath: lockStartPID.path) }
    let inflightPID = Int32((try String(contentsOf: lockStartPID, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines))!
    assert(lockStartCount() == 2)

    lockedStartup.screenDidLock()
    assert(lockedStartup.antigravityRefreshTask == nil && !lockedStartup.antigravityReading && lockedStartup.nextScheduledAntigravityPollDate == nil)
    for _ in 0..<60 where kill(inflightPID, 0) == 0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    assert(kill(inflightPID, 0) == -1 && errno == ESRCH, "Locking must terminate an in-flight automatic agy process")
    assert(lockedStartup.antigravityState?.lastError == nil)

    // Unlocking after the cancellation guard recovers automatically.
    try FileManager.default.removeItem(at: lockStartGate)
    lockClock.advance(10)
    lockedStartup.screenDidUnlock()
    try await waitForMenu(timeout: 5.0) { lockedStartup.antigravityRefreshTask == nil && lockStartCount() == 3 && lockedStartup.antigravityState?.lastError == nil }

    print("Antigravity legacy CLI cache retention, dynamic timer scheduling, and display/lock startup + in-flight cancellation checks passed.")
}

@MainActor private func checkAntigravitySwitchFailureResumesPolling(codex: Snapshot) async throws {
    final class MockFailingSwitchKeychain: AntigravityKeychainAccessing, @unchecked Sendable {
        private let lock = NSLock()
        var stored: String?
        var failWrites = false
        private var revision = 0
        init(stored: String?) { self.stored = stored }
        func readCredential() throws -> String? { lock.withLock { stored } }
        func removeCredential() throws { lock.withLock { stored = nil } }
        func writeCredential(_ blob: String) throws {
            try lock.withLock {
                if failWrites {
                    throw NSError(domain: "MockSwitchKeychain", code: 42, userInfo: [NSLocalizedDescriptionKey: "Simulated Keychain write failure"])
                }
                stored = blob
                revision += 1
            }
        }
        func quotaLoginRevision() -> String? { lock.withLock { "login-\(revision)" } }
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

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("limitArc-ui-agy-switch-poll-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let executable = temp.appendingPathComponent("agy")
    let callsFile = temp.appendingPathComponent("calls")
    try agyFixture.write(to: temp.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
    try """
    #!/usr/bin/python3
    from pathlib import Path
    import sys, time
    root = Path(__file__).parent
    if sys.argv[1:] == ['--version']:
        print('1.5.22')
        sys.exit(0)
    assert sys.argv[1:] == ['usage', '--output-format', 'json']
    with (root / 'calls').open('a') as log:
        print('usage', file=log)
    time.sleep(0.02)
    print((root / 'usage.json').read_text())
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    func callCount() -> Int {
        guard let text = try? String(contentsOf: callsFile, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    let blobA = makeBlob(token: "rt-swpoll-a", sub: "sub-swpoll-a", email: "swpoll-a@example.invalid")
    let blobB = makeBlob(token: "rt-swpoll-b", sub: "sub-swpoll-b", email: "swpoll-b@example.invalid")
    let keychain = MockFailingSwitchKeychain(stored: blobB)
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

    let suite = UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    prefs.set(false, forKey: "antigravityManualRefreshOnly")

    let provider = GoogleAntigravityQuotaProvider(
        executableURL: executable,
        cacheURL: temp.appendingPathComponent("current.json"),
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        profileID: idA,
        loginRevision: { keychain.quotaLoginRevision() },
        verifiedLoginRevision: regA.registry.activeLoginRevision,
        autoRefreshInterval: 0.30
    )
    let menu = MenuApp(antigravityProvider: provider, antigravityStore: store, preferences: prefs)
    defer { menu.invalidateAntigravityPollTimer() }
    menu.snapshot = codex
    menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(menu.item) }
    menu.antigravityProfiles = try store.summaries()

    // Initial poll completes and schedules the 0.30s one-shot poll timer.
    menu.pollAntigravityQuota()
    try await waitForMenu(timeout: 3.0) {
        menu.antigravityRefreshTask == nil && callCount() == 1 && menu.nextScheduledAntigravityPollDate != nil
    }

    // 1. Desktop exit timeout outlives the 0.30s one-shot timer; timer fires while busy and gets skipped.
    //    After the switch times out, busy state must clear and automatic polling must resume on its own.
    var reportedErrors: [(title: String, busyDuringReport: Bool)] = []
    let timeoutHooks = AntigravityDesktopSwitchHooks(
        runningDesktopBundleURLs: { [temp.appendingPathComponent("Antigravity.app")] },
        confirmRunningDesktop: { _ in .switchAndRelaunch },
        terminateRunningDesktop: {},
        isDesktopRunning: { true },
        openDesktop: { _ in false },
        isCLIRunning: { false },
        reportError: { app, title, _, _ in
            reportedErrors.append((title, app.agyActionBusy))
        },
        exitTimeout: 0.48,
        pollInterval: .milliseconds(20),
        relaunchDelay: .milliseconds(10)
    )
    let timeoutTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: timeoutHooks)
    assert(timeoutTask != nil && menu.agyActionBusy && menu.switchingAntigravityID == idB)
    await timeoutTask?.value
    assert(reportedErrors.count == 1 && reportedErrors[0].title == "Antigravity 桌面端尚未退出" && reportedErrors[0].busyDuringReport)
    assert(!menu.agyActionBusy && menu.switchingAntigravityID == nil && menu.agyActionStatus == nil)
    assert((try! store.activeProfile())?.id == idA)
    try await waitForMenu(timeout: 2.5) { callCount() >= 2 && menu.antigravityRefreshTask == nil }

    // 2. Keychain write error after the 0.30s one-shot timer expires during the exit wait.
    //    After the error exit path runs, busy state must clear and automatic polling must resume on its own.
    try await waitForMenu(timeout: 2.0) { menu.nextScheduledAntigravityPollDate != nil }
    let callsBeforeWriteFailure = callCount()
    keychain.failWrites = true
    let exitReleaseAt = Date().addingTimeInterval(0.38)
    let writeFailHooks = AntigravityDesktopSwitchHooks(
        runningDesktopBundleURLs: { [temp.appendingPathComponent("Antigravity.app")] },
        confirmRunningDesktop: { _ in .switchOnly },
        terminateRunningDesktop: {},
        isDesktopRunning: { Date() < exitReleaseAt },
        openDesktop: { _ in false },
        isCLIRunning: { false },
        reportError: { app, title, _, _ in
            reportedErrors.append((title, app.agyActionBusy))
        },
        exitTimeout: 0.80,
        pollInterval: .milliseconds(20),
        relaunchDelay: .milliseconds(10)
    )
    let writeFailTask = menu.performAntigravityAccountSwitch(idB, fromManager: false, hooks: writeFailHooks)
    assert(writeFailTask != nil && menu.agyActionBusy && menu.switchingAntigravityID == idB)
    await writeFailTask?.value
    assert(reportedErrors.count == 2 && reportedErrors[1].title == "Antigravity 账号切换失败" && reportedErrors[1].busyDuringReport)
    assert(!menu.agyActionBusy && menu.switchingAntigravityID == nil && menu.agyActionStatus == nil)
    assert((try! store.activeProfile())?.id == idA)
    try await waitForMenu(timeout: 2.5) { callCount() >= callsBeforeWriteFailure + 1 && menu.antigravityRefreshTask == nil }
    print("Antigravity failed/timed-out account switch timer recovery checks passed.")
}

@MainActor private func checkAntigravityReadings() {
    let groups = try! AntigravityUsageJSON.parse(Data(agyFixture.utf8))
    let reset = groups[0].buckets[1].resetTime!
    assert(QuotaDisplayTime.formatter(timeZone: TimeZone(identifier: "America/Chicago")!).string(from: reset) == "11月21日 01:30")
    assert(QuotaDisplayTime.formatter(timeZone: TimeZone(identifier: "Asia/Shanghai")!).string(from: reset) == "11月21日 15:30")
    for (status, error, expected, recovery) in [
        (AntigravityQuotaState.Status.cliUnavailable, AntigravityQuotaError.executableUnavailable, "CLI 未安装", "安装 Antigravity CLI 后刷新。"),
        (.cliUnavailable, .unsupportedVersion, "CLI 版本不支持", "请升级 Antigravity CLI 至 1.5.22+ 后刷新。"),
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
    var cachedData = PopoverData()
    let cachedFailure = AntigravityQuotaState(status: .stale, snapshot: snapshot, isStale: true,
                                               lastError: .timedOut, retryAt: nil)
    cachedData.antigravityState = cachedFailure
    assert(cachedData.updateText(for: .antigravity, now: baseNow).hasPrefix("读取超时 · 缓存 "))
    assert(AntigravityQuotaPresentation(state: cachedFailure, isRefreshing: false).connectionStatus.text == "读取超时")
    cachedData.refreshingAntigravity = true
    assert(cachedData.updateText(for: .antigravity, now: baseNow) == "更新中…")
    let live = PopoverQuotaPair(pool: .gemini, quota: snapshot, now: baseNow)
    assert(live.fiveHour.warning == nil && live.weekly.warning == nil)
    assert(live.fiveHour.resetHelp != live.weekly.resetHelp)
    assert(live.fiveHour.resetText(for: .fiveHour, now: baseNow) == "2h 05m 后")
    assert(live.weekly.resetText(for: .weekly, now: baseNow) == QuotaDisplayTime.compactTimestamp(baseNow.addingTimeInterval(500_000)))
    assert(live.fiveHour.resetText(for: .fiveHour, now: baseNow.addingTimeInterval(60)) == "2h 04m 后")
    let weeklyTarget = baseNow.addingTimeInterval(500_000)
    let fiveHourCompact = live.fiveHour.compactResetLines(for: .fiveHour, now: baseNow)
    assert(fiveHourCompact.primary == "2h05m" && fiveHourCompact.secondary == nil)
    assert(live.fiveHour.compactResetText(for: .fiveHour, now: baseNow) == "2h05m")
    let weeklyCompact = live.weekly.compactResetLines(for: .weekly, now: baseNow)
    assert(weeklyCompact.primary == QuotaDisplayTime.compactDate(weeklyTarget)
           && weeklyCompact.secondary == QuotaDisplayTime.compactTime(weeklyTarget))
    assert(live.weekly.compactResetText(for: .weekly, now: baseNow) == QuotaDisplayTime.compactTimestamp(weeklyTarget))
    let missingCompact = PopoverQuotaReading(percent: 80, reset: nil).compactResetLines(for: .weekly, now: baseNow)
    assert(missingCompact.primary == "–" && missingCompact.secondary == nil)
    let estimatedCompact = PopoverQuotaReading(percent: 100, reset: weeklyTarget, estimated: true).compactResetLines(for: .weekly, now: baseNow)
    assert(estimatedCompact.primary == "已重置" && estimatedCompact.secondary == nil)
    let pastCompact = PopoverQuotaReading(percent: 40, reset: baseNow.addingTimeInterval(-10)).compactResetLines(for: .weekly, now: baseNow)
    assert(pastCompact.primary == "待刷新" && pastCompact.secondary == nil)
    let expiry = baseNow.addingTimeInterval(7_501)
    let estimated = PopoverQuotaPair(pool: .gemini, quota: snapshot, now: expiry)
    assert(estimated.fiveHour.estimated && estimated.fiveHour.percent == 100 && estimated.weekly.percent == 94)
    let daysLater = baseNow.addingTimeInterval(2 * 24 * 60 * 60)
    let oldCache = PopoverQuotaPair(pool: .gemini, quota: snapshot, now: daysLater)
    assert(oldCache.fiveHour.percent == 76 && !oldCache.fiveHour.estimated && oldCache.weekly.percent == 94)
    assert(oldCache.fiveHour.compactResetText(for: .fiveHour, now: daysLater) == "待刷新")
    assert(live.fiveHour.compactResetText(for: .fiveHour, now: daysLater) == "待刷新")
    assert(liveGroups[0].buckets[0].displayedPercent(fetchedAt: expiry, now: expiry) == 76)
}

@MainActor private func waitForMenu(timeout: TimeInterval = 3, line: UInt = #line, _ test: () -> Bool) async throws {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !test() && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    guard test() else { throw NSError(domain: "Antigravity menu timed out at line \(line)", code: 1) }
}
