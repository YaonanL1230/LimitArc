import AppKit
import SwiftUI

enum AntigravityClientLauncher {
    static func desktopApplicationURL() -> URL? {
        let candidates = [
            URL(fileURLWithPath: "/Applications/Antigravity.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Antigravity.app"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @MainActor
    static func openDesktop(at bundleURL: URL? = nil) async -> Bool {
        guard let url = bundleURL ?? desktopApplicationURL() else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil
    }

    static func continueCLIInTerminal() -> Bool {
        guard AntigravityQuotaCLI.findExecutable() != nil else { return false }
        let scriptSource = """
        tell application "Terminal"
            activate
            do script "agy -c"
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else { return false }
        _ = script.executeAndReturnError(&error)
        return error == nil
    }

    static func launchOfficialCLIInTerminal() -> Bool {
        guard AntigravityQuotaCLI.findExecutable() != nil else { return false }
        let scriptSource = """
        tell application "Terminal"
            activate
            do script "agy"
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: scriptSource) else { return false }
        _ = script.executeAndReturnError(&error)
        return error == nil
    }

    static func runningDesktopApplications() -> [NSRunningApplication] {
        let targets = [
            URL(fileURLWithPath: "/Applications/Antigravity.app").resolvingSymlinksInPath().path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Antigravity.app")
                .resolvingSymlinksInPath().path,
        ]
        return NSWorkspace.shared.runningApplications.filter { app in
            guard !app.isTerminated else { return false }
            if let bundlePath = app.bundleURL?.resolvingSymlinksInPath().path, targets.contains(bundlePath) {
                return true
            }
            return app.bundleIdentifier?.lowercased().contains("antigravity") == true && app.localizedName == "Antigravity"
        }
    }

    static func isCLIRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "agy"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

enum AntigravityDesktopSwitchAction: Equatable, Sendable {
    case switchAndRelaunch
    case switchOnly
    case cancel

    static func fromAlertResponse(_ response: NSApplication.ModalResponse) -> Self {
        switch response {
        case .alertFirstButtonReturn: return .switchAndRelaunch
        case .alertSecondButtonReturn: return .switchOnly
        default: return .cancel
        }
    }
}

struct AntigravityDesktopSwitchHooks {
    var runningDesktopBundleURLs: () -> [URL?]
    var confirmRunningDesktop: (String) -> AntigravityDesktopSwitchAction
    var terminateRunningDesktop: () -> Void
    var isDesktopRunning: () -> Bool
    var openDesktop: @MainActor (URL?) async -> Bool
    var isCLIRunning: @Sendable () -> Bool
    var reportError: (MenuApp, String, String, Bool) -> Void
    var exitTimeout: TimeInterval = 8
    var pollInterval: Duration = .milliseconds(100)
    var relaunchDelay: Duration = .milliseconds(250)

    static let live = Self(
        runningDesktopBundleURLs: {
            AntigravityClientLauncher.runningDesktopApplications().map(\.bundleURL)
        },
        confirmRunningDesktop: { targetTitle in
            let alert = MenuApp.antigravityRunningDesktopAlert(targetTitle: targetTitle)
            NSApp.activate(ignoringOtherApps: true)
            return AntigravityDesktopSwitchAction.fromAlertResponse(alert.runModal())
        },
        terminateRunningDesktop: {
            for app in AntigravityClientLauncher.runningDesktopApplications() {
                app.terminate()
            }
        },
        isDesktopRunning: {
            !AntigravityClientLauncher.runningDesktopApplications().isEmpty
        },
        openDesktop: { url in
            await AntigravityClientLauncher.openDesktop(at: url)
        },
        isCLIRunning: {
            AntigravityClientLauncher.isCLIRunning()
        },
        reportError: { app, title, details, fromManager in
            app.showAccountError(title, details: details, fromManager: fromManager)
        }
    )
}

extension MenuApp {
    func toggleAntigravityAccountWake(enabled: Bool) {
        let accountID = AntigravityQuotaSnapshot.currentAccountID
        guard updatingAgyWakeKey == nil, !agyActionBusy else { return }
        updatingAgyWakeKey = accountID
        publishPopover()
        syncAccountManagerModel()
        backend("agy-wake-toggle", arguments: ["--account-id", accountID, enabled ? "--enable" : "--disable"]) { code, output in
            self.updatingAgyWakeKey = nil
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(AntigravityWakeSnapshot.self, from: data) {
                self.snapshot.agyWake = updated
                self.agyWakeFeedback = enabled ? "已保存：自动唤醒已开启" : "已保存：自动唤醒已关闭"
            } else {
                self.agyWakeFeedback = "保存失败，已恢复原状态"
                self.reportOperationIssue("Antigravity 自动唤醒未保存", details: output.isEmpty ? "请重新打开面板后重试。" : output)
            }
            self.publishPopover()
            self.syncAccountManagerModel()
            self.refresh()
        }
    }

    func toggleAntigravityPoolWake(pool: String, enabled: Bool) {
        let accountID = AntigravityQuotaSnapshot.currentAccountID
        guard updatingAgyWakeKey == nil, !agyActionBusy else { return }
        updatingAgyWakeKey = accountID + ":" + pool
        publishPopover()
        syncAccountManagerModel()
        backend("agy-wake-toggle", arguments: ["--account-id", accountID, "--pool", pool, enabled ? "--enable" : "--disable"]) { code, output in
            self.updatingAgyWakeKey = nil
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(AntigravityWakeSnapshot.self, from: data) {
                self.snapshot.agyWake = updated
                let poolTitle = pool == "gemini" ? "Gemini" : "Claude / GPT"
                self.agyWakeFeedback = enabled ? "已开启 \(poolTitle) 定时唤醒" : "已关闭 \(poolTitle) 定时唤醒"
            } else {
                self.reportOperationIssue("模型池定时唤醒未保存", details: output.isEmpty ? "请重新打开面板后重试。" : output)
            }
            self.publishPopover()
            self.syncAccountManagerModel()
            self.refresh()
        }
    }

    func updateCodexWakeModel(model: String?, effort: String?) {
        guard !updatingCodexWakeModel else { return }
        updatingCodexWakeModel = true
        publishPopover()
        syncAccountManagerModel()
        backend("codex-wake-model", arguments: ["--model=\(model ?? "")", "--effort=\(effort ?? "")"]) { code, output in
            self.updatingCodexWakeModel = false
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(CodexWakeModelUpdate.self, from: data) {
                self.snapshot.codexWakeModel = updated.codexWakeModel
                self.snapshot.codexWakeReasoningEffort = updated.codexWakeReasoningEffort
                self.snapshot.effectiveCodexWakeModel = updated.effectiveCodexWakeModel
                self.snapshot.effectiveCodexWakeReasoningEffort = updated.effectiveCodexWakeReasoningEffort
                self.snapshot.recommendedCodexWakeModel = updated.recommendedCodexWakeModel
                self.snapshot.recommendedCodexWakeReasoningEffort = updated.recommendedCodexWakeReasoningEffort
                if let models = updated.codexWakeModels {
                    self.snapshot.codexWakeModels = models
                }
            } else {
                self.reportOperationIssue("Codex 唤醒模型未保存", details: output.isEmpty ? "请重新打开面板后重试。" : output)
            }
            self.publishPopover()
            self.syncAccountManagerModel()
        }
    }

    func setAntigravityWakeModel(pool: String, model: String?) {
        let accountID = AntigravityQuotaSnapshot.currentAccountID
        guard updatingAgyWakeKey == nil, !agyActionBusy else { return }
        updatingAgyWakeKey = "\(accountID):\(pool):model"
        publishPopover()
        syncAccountManagerModel()
        backend("agy-wake-model", arguments: ["--account-id", accountID, "--pool", pool, "--model=\(model ?? "")"]) { code, output in
            self.updatingAgyWakeKey = nil
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(AntigravityWakeSnapshot.self, from: data) {
                self.snapshot.agyWake = updated
                let poolTitle = pool == "gemini" ? "Gemini" : "Claude / GPT"
                self.agyWakeFeedback = model?.isEmpty == false
                    ? "已设置 \(poolTitle) 唤醒模型：\(model!)"
                    : "已恢复 \(poolTitle) 默认最轻模型"
            } else {
                self.agyWakeFeedback = "模型保存失败，已恢复原状态"
                self.reportOperationIssue("Antigravity 唤醒模型未保存", details: output.isEmpty ? "请重新打开面板后重试。" : output)
            }
            self.publishPopover()
            self.syncAccountManagerModel()
        }
    }

    func refreshAntigravityWakeModels() {
        guard !refreshingAgyWakeModels, !agyActionBusy else { return }
        refreshingAgyWakeModels = true
        publishPopover()
        syncAccountManagerModel()
        backend("agy-wake-models") { code, output in
            self.refreshingAgyWakeModels = false
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(AntigravityWakeSnapshot.self, from: data) {
                self.snapshot.agyWake = updated
                self.agyWakeFeedback = "已刷新 Antigravity 可用模型列表"
            } else {
                self.reportOperationIssue("无法刷新 Antigravity 模型列表", details: output.isEmpty ? "请确认 agy CLI 可用后重试。" : output)
            }
            self.publishPopover()
            self.syncAccountManagerModel()
        }
    }

    @objc func openAntigravityDesktop() {
        dismissPanel()
        Task { @MainActor in
            if !(await AntigravityClientLauncher.openDesktop()) {
                showAccountError("无法打开 Antigravity 桌面端",
                                 details: "请确认已安装 Antigravity.app。")
            }
        }
    }

    @objc func continueAntigravityCLI() {
        dismissPanel()
        if !AntigravityClientLauncher.continueCLIInTerminal() {
            showAccountError("无法续接 agy 会话", details: "请确认已安装 Antigravity CLI (agy)，并允许打开“终端”。")
        }
    }

    private var antigravityRequestGuard: AntigravityRequestGuard? {
        guard !root.isEmpty else { return nil }
        return .activeSession(
            root: URL(fileURLWithPath: root, isDirectory: true),
            keychain: antigravityStore?.keychain ?? SecurityCLIKeychainBridge()
        )
    }

    private var currentUsableAntigravitySnapshot: AntigravityQuotaSnapshot? {
        antigravityState?.usableSnapshot
    }

    func invalidateAntigravityRefresh() {
        agyGeneration += 1
        antigravityRefreshTask?.cancel()
        antigravityRefreshTask = nil
        antigravityReading = false
        agyRefreshingAutomatically = false
        agyManualRefreshPending = false
    }

    func enrollCurrentAntigravity(fromManager: Bool = false) {
        guard let store = antigravityStore, !agyActionBusy, switchingAntigravityID == nil else { return }
        let quota = currentUsableAntigravitySnapshot
        agyActionStatus = "正在收录 Antigravity 登录…"
        publishPopover()
        syncAccountManagerModel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.agyActionStatus = nil
                self.publishPopover()
                self.syncAccountManagerModel()
                self.scheduleAntigravityPollTimer()
            }
            do {
                self.invalidateAntigravityRefresh()
                await self.antigravityProvider.cancelRefreshAndWait()
                let result = try await store.performIO {
                    try store.syncCurrentFromKeychain(enrollIfMissing: true, currentQuota: quota)
                }
                guard result.foundCredential else {
                    self.showAccountError(
                        "未检测到当前 Antigravity 登录",
                        details: "请先通过官方 agy CLI 或 Antigravity 桌面端完成登录，再点「收录当前登录」。",
                        fromManager: fromManager
                    )
                    return
                }
                self.antigravityProfiles = result.registry.profiles.map {
                    $0.summary(isCurrent: $0.id == result.registry.activeProfileID)
                }
                let active = result.registry.profiles.first(where: { $0.id == result.registry.activeProfileID })
                if let active {
                    self.invalidateAntigravityRefresh()
                    self.antigravityState = await self.antigravityProvider.replaceActiveContext(
                        accountID: AntigravityQuotaSnapshot.currentAccountID,
                        profileID: active.id,
                        cachedSnapshot: active.lastQuotaSnapshot,
                        requestGuard: self.antigravityRequestGuard,
                        verifiedLoginRevision: result.registry.activeLoginRevision
                    )
                    self.scheduleResetDisplay()
                    self.scheduleAntigravityPollTimer()
                }
                if result.enrolledNew {
                    self.agyFeedbackMessage = active?.lastQuotaSnapshot == nil
                        ? "已收录当前 Antigravity 账号，按 ⌘R 可刷新额度"
                        : "已收录当前 Antigravity 账号"
                } else {
                    self.agyFeedbackMessage = "已关联当前 Antigravity 登录"
                }
                self.publishPopover()
                self.syncAccountManagerModel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    if self?.agyFeedbackMessage?.hasPrefix("已收录当前 Antigravity 账号") == true
                        || self?.agyFeedbackMessage == "已关联当前 Antigravity 登录" {
                        self?.agyFeedbackMessage = nil
                        self?.publishPopover()
                        self?.syncAccountManagerModel()
                    }
                }
            } catch {
                self.showAccountError("无法收录 Antigravity 账号", details: error.localizedDescription, fromManager: fromManager)
            }
        }
    }

    func startAddAntigravityAccount(fromManager: Bool = false) {
        guard let store = antigravityStore, !agyActionBusy, switchingAntigravityID == nil else { return }
        if antigravityProfiles.count >= AntigravityAccountStore.maxProfiles {
            showAccountError("已达到账号上限", details: "最多支持收录 \(AntigravityAccountStore.maxProfiles) 个 Antigravity 账号。", fromManager: fromManager)
            return
        }
        dismissPanel()
        let quota = currentUsableAntigravitySnapshot
        agyActionStatus = "正在读取当前 Antigravity 登录…"
        publishPopover()
        syncAccountManagerModel()
        agyEnrollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.agyActionStatus = nil
                self.agyEnrollTask = nil
                self.publishPopover()
                self.syncAccountManagerModel()
                self.scheduleAntigravityPollTimer()
            }
            let beforeFingerprint: String?
            do {
                self.invalidateAntigravityRefresh()
                await self.antigravityProvider.cancelRefreshAndWait()
                beforeFingerprint = try await store.performIO { try store.currentFingerprint() }
                if beforeFingerprint != nil {
                    let res = try await store.performIO {
                        try store.syncCurrentFromKeychain(enrollIfMissing: true, currentQuota: quota)
                    }
                    self.antigravityProfiles = res.registry.profiles.map {
                        $0.summary(isCurrent: $0.id == res.registry.activeProfileID)
                    }
                }
            } catch {
                self.showAccountError("无法读取当前 Antigravity 登录", details: error.localizedDescription, fromManager: fromManager)
                return
            }
            guard !Task.isCancelled else { return }

            if AntigravityClientLauncher.launchOfficialCLIInTerminal() {
                self.agyActionStatus = "请在终端中完成官方 agy 登录（若已登录请先 /logout）…"
                self.publishPopover()
                self.syncAccountManagerModel()
                let deadline = Date().addingTimeInterval(600)
                while Date() < deadline && !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    let current = try? await store.performIO { try store.currentFingerprint() }
                    if let current, current != beforeFingerprint {
                        do {
                            let res = try await store.performIO {
                                try store.syncCurrentFromKeychain(enrollIfMissing: true)
                            }
                            self.antigravityProfiles = res.registry.profiles.map {
                                $0.summary(isCurrent: $0.id == res.registry.activeProfileID)
                            }
                            if let active = res.registry.profiles.first(where: { $0.id == res.registry.activeProfileID }) {
                                self.invalidateAntigravityRefresh()
                                self.antigravityState = await self.antigravityProvider.replaceActiveContext(
                                    accountID: AntigravityQuotaSnapshot.currentAccountID,
                                    profileID: active.id,
                                    cachedSnapshot: active.lastQuotaSnapshot,
                                    requestGuard: self.antigravityRequestGuard,
                                    verifiedLoginRevision: res.registry.activeLoginRevision
                                )
                            }
                            self.agyActionStatus = nil
                            self.agyFeedbackMessage = res.enrolledNew ? "已收录新 Antigravity 账号，按 ⌘R 可刷新额度" : "已切换到已收录账号"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                                if self?.agyFeedbackMessage?.hasPrefix("已收录新") == true || self?.agyFeedbackMessage == "已切换到已收录账号" {
                                    self?.agyFeedbackMessage = nil
                                    self?.publishPopover()
                                    self?.syncAccountManagerModel()
                                }
                            }
                        } catch {
                            self.agyActionStatus = nil
                            self.showAccountError("收录新账号失败", details: error.localizedDescription, fromManager: fromManager)
                        }
                        self.scheduleResetDisplay()
                        self.restoreCallerWindow(fromManager: fromManager)
                        return
                    }
                }
            } else if await AntigravityClientLauncher.openDesktop() {
                self.showAccountError(
                    "请在 Antigravity 桌面端登录新账号",
                    details: "完成新账号登录后，回到「账号管理」点击「收录当前登录」即可添加到列表。",
                    fromManager: fromManager
                )
            } else {
                self.showAccountError(
                    "未找到 Antigravity 客户端",
                    details: "请先安装官方 Antigravity CLI (agy) 或 Antigravity.app。",
                    fromManager: fromManager
                )
            }
        }
    }

    static func antigravityRunningDesktopAlert(targetTitle: String) -> NSAlert {
        let alert = AppBrand.alert()
        alert.alertStyle = .warning
        alert.messageText = "Antigravity 桌面端正在运行"
        alert.informativeText = "切换账号需要先退出 Antigravity 桌面端并清理认证缓存。可选择在切换完成后自动重启桌面端。\n\n目标账号：\(targetTitle)"
        alert.addButton(withTitle: "切换并重启桌面端")
        alert.addButton(withTitle: "仅退出并切换")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        return alert
    }

    func switchAntigravityAccount(_ id: String, fromManager: Bool = false) {
        performAntigravityAccountSwitch(id, fromManager: fromManager, hooks: .live)
    }

    @discardableResult
    func performAntigravityAccountSwitch(
        _ id: String,
        fromManager: Bool = false,
        hooks: AntigravityDesktopSwitchHooks
    ) -> Task<Void, Never>? {
        guard let store = antigravityStore, !agyActionBusy, switchingAntigravityID == nil,
              let targetSummary = antigravityProfiles.first(where: { $0.id == id }),
              !targetSummary.isCurrent else { return nil }

        let runningURLs = hooks.runningDesktopBundleURLs()
        let desktopWasRunning = !runningURLs.isEmpty
        var shouldRelaunchDesktop = false
        var relaunchURL: URL?
        if desktopWasRunning {
            dismissPanel()
            let decision = hooks.confirmRunningDesktop(targetSummary.effectiveTitle)
            guard decision != .cancel else {
                restoreCallerWindow(fromManager: fromManager)
                return nil
            }
            shouldRelaunchDesktop = (decision == .switchAndRelaunch)
            relaunchURL = runningURLs.compactMap { $0 }.first ?? AntigravityClientLauncher.desktopApplicationURL()
            hooks.terminateRunningDesktop()
        }

        let cliWasRunning = hooks.isCLIRunning()
        invalidateAntigravityRefresh()
        switchingAntigravityID = id
        agyActionStatus = desktopWasRunning
            ? "正在退出 Antigravity 桌面端…"
            : "正在切换到 \(targetSummary.effectiveTitle)…"
        publishPopover()
        syncAccountManagerModel()

        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.switchingAntigravityID = nil
                self.agyActionStatus = nil
                self.publishPopover()
                self.syncAccountManagerModel()
                self.scheduleAntigravityPollTimer()
            }
            if desktopWasRunning {
                let waitUntil = Date().addingTimeInterval(hooks.exitTimeout)
                while Date() < waitUntil && hooks.isDesktopRunning() {
                    try? await Task.sleep(for: hooks.pollInterval)
                }
                if hooks.isDesktopRunning() {
                    self.agyActionStatus = nil
                    hooks.reportError(
                        self,
                        "Antigravity 桌面端尚未退出",
                        "等待 Antigravity 桌面端退出超时，已取消本次切换。请先手动退出桌面端后重试。",
                        fromManager
                    )
                    return
                }
                self.agyActionStatus = "正在切换到 \(targetSummary.effectiveTitle)…"
                self.publishPopover()
                self.syncAccountManagerModel()
            }
            do {
                let quota = self.currentUsableAntigravitySnapshot
                await self.antigravityProvider.cancelRefreshAndWait()
                let result = try await store.performIO { try store.switchToProfile(id: id, currentQuota: quota) }
                self.antigravityProfiles = result.registry.profiles.map {
                    $0.summary(isCurrent: $0.id == result.registry.activeProfileID)
                }
                let nextState = await self.antigravityProvider.replaceActiveContext(
                    accountID: AntigravityQuotaSnapshot.currentAccountID,
                    profileID: result.target.id,
                    cachedSnapshot: result.target.lastQuotaSnapshot,
                    requestGuard: self.antigravityRequestGuard,
                    verifiedLoginRevision: result.registry.activeLoginRevision
                )
                self.antigravityState = nextState
                self.scheduleResetDisplay()
                if shouldRelaunchDesktop {
                    self.agyActionStatus = "正在重启 Antigravity 桌面端…"
                    self.publishPopover()
                    self.syncAccountManagerModel()
                    try? await Task.sleep(for: hooks.relaunchDelay)
                    let relaunched = await hooks.openDesktop(relaunchURL)
                    self.agyActionStatus = nil
                    if relaunched {
                        if cliWasRunning {
                            self.agyFeedbackMessage = "已切换到 \(result.target.effectiveTitle) 并重启桌面端；请新开或重开 agy 会话后按 ⌘R"
                        } else {
                            self.agyFeedbackMessage = "已切换到 \(result.target.effectiveTitle) 并重启桌面端；按 ⌘R 刷新额度"
                        }
                    } else {
                        self.agyFeedbackMessage = "已切换到 \(result.target.effectiveTitle)；未能自动重启桌面端，请手动打开"
                        hooks.reportError(
                            self,
                            "账号已切换，但无法重启 Antigravity 桌面端",
                            "已切换到「\(result.target.effectiveTitle)」，请手动重新打开 Antigravity.app。",
                            fromManager
                        )
                    }
                } else {
                    self.agyActionStatus = nil
                    if cliWasRunning {
                        self.agyFeedbackMessage = "已切换到 \(result.target.effectiveTitle)；请新开或重开 agy 会话后按 ⌘R"
                    } else {
                        self.agyFeedbackMessage = "已切换到 \(result.target.effectiveTitle)；按 ⌘R 刷新额度"
                    }
                    if fromManager { self.restoreCallerWindow(fromManager: true) }
                }
                if result.target.lastQuotaSnapshot?.cliIdentity == nil {
                    self.agyActionStatus = "正在核实 Antigravity 登录与额度…"
                    self.publishPopover()
                    self.syncAccountManagerModel()
                    let profileID = result.target.id
                    let state = await self.antigravityProvider.establishSwitchedProfileQuota { revision in
                        store.verifiesSwitchedLogin(profileID: profileID, revision: revision)
                    }
                    self.antigravityState = state
                    if state.lastError == nil {
                        self.rememberAntigravityQuota(state.snapshot)
                        self.observeAntigravityPace(state.snapshot)
                        self.observeAntigravityNotifications(state.snapshot)
                    }
                    self.scheduleResetDisplay()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if self?.agyFeedbackMessage?.hasPrefix("已切换到 ") == true {
                        self?.agyFeedbackMessage = nil
                        self?.publishPopover()
                        self?.syncAccountManagerModel()
                    }
                }
            } catch {
                self.agyActionStatus = nil
                hooks.reportError(self, "Antigravity 账号切换失败", error.localizedDescription, fromManager)
            }
        }
    }

    func renameAntigravityAccount(_ id: String, fromManager: Bool = false) {
        guard let store = antigravityStore, !agyActionBusy, switchingAntigravityID == nil,
              let profile = antigravityProfiles.first(where: { $0.id == id }) else { return }
        dismissPanel()
        let placeholder = profile.email?.split(separator: "@").first.map(String.init) ?? profile.effectiveTitle
        guard let newValue = AppBrand.promptSingleLineText(
            title: "自定义 Antigravity 显示名称",
            informative: (profile.email ?? "本地指纹账号 \(profile.id.prefix(6))") + "\n最多 40 个字符。留空恢复默认名称；不改变登录身份或额度。",
            initialValue: profile.displayName ?? "",
            placeholder: placeholder,
            accessibilityLabel: "自定义 Antigravity 显示名称"
        ) else {
            restoreCallerWindow(fromManager: fromManager)
            return
        }
        do {
            let registry = try store.renameProfile(id: id, displayName: newValue)
            antigravityProfiles = registry.profiles.map { $0.summary(isCurrent: $0.id == registry.activeProfileID) }
            publishPopover()
            syncAccountManagerModel()
            restoreCallerWindow(fromManager: fromManager)
        } catch {
            showAccountError("显示名称未保存", details: error.localizedDescription, fromManager: fromManager)
        }
    }

    func removeAntigravityAccount(_ id: String, fromManager: Bool = false) {
        guard let store = antigravityStore, !agyActionBusy, switchingAntigravityID == nil,
              let profile = antigravityProfiles.first(where: { $0.id == id }) else { return }
        guard confirmRemovalAlert(
            title: "移除 Antigravity 账号“\(profile.effectiveTitle)”？",
            informative: (profile.email ?? "本地指纹账号 \(profile.id.prefix(6))") + "\n仅从 LimitArc 列表与缓存中移除；不会注销官方终端或修改远端账号。"
        ) else {
            restoreCallerWindow(fromManager: fromManager)
            return
        }
        Task { await performAntigravityRemoval(id, store: store, fromManager: fromManager) }
    }

    func performAntigravityRemoval(_ id: String, store: AntigravityAccountStore,
                                  fromManager: Bool = false) async {
        guard !agyActionBusy, let profile = antigravityProfiles.first(where: { $0.id == id }) else { return }
        agyActionStatus = "正在移除 Antigravity 账号…"
        publishPopover()
        syncAccountManagerModel()
        defer {
            agyActionStatus = nil
            publishPopover()
            syncAccountManagerModel()
            scheduleAntigravityPollTimer()
        }
        invalidateAntigravityRefresh()
        await antigravityProvider.cancelRefreshAndWait()
        do {
            let registry = try await store.performIO { try store.removeProfile(id: profile.id) }
            if profile.isCurrent {
                antigravityState = await antigravityProvider.replaceActiveContext(
                    accountID: AntigravityQuotaSnapshot.currentAccountID, cachedSnapshot: nil,
                    requestGuard: antigravityRequestGuard
                )
                scheduleResetDisplay()
            }
            antigravityProfiles = registry.profiles.map { $0.summary(isCurrent: $0.id == registry.activeProfileID) }
            restoreCallerWindow(fromManager: fromManager)
        } catch {
            showAccountError("无法移除 Antigravity 账号", details: error.localizedDescription, fromManager: fromManager)
        }
    }

    func recoverAntigravityQuota() {
        guard !agyActionBusy, antigravityRefreshTask == nil,
              antigravityState?.lastError == .providerRestricted else { return }
        let generation = agyGeneration
        agyActionStatus = "正在手动检查服务商限制…"
        publishPopover()
        syncAccountManagerModel()
        antigravityRefreshTask = Task { @MainActor [weak self, antigravityProvider] in
            guard let self else { return }
            defer {
                if generation == agyGeneration {
                    agyActionStatus = nil
                    antigravityRefreshTask = nil
                    scheduleAntigravityPollTimer()
                    publishPopover()
                    syncAccountManagerModel()
                }
            }
            var unverifiedLogin = await antigravityProvider.recoveryBlockedByUnverifiedLogin()
            if unverifiedLogin, let store = self.antigravityStore {
                let relinked: (registry: AntigravityProfileRegistry, switchedExternally: Bool)? = try? await store.performIO {
                    let before = try store.loadRegistry()
                    let synced = try store.syncCurrentFromKeychain(enrollIfMissing: false, currentQuota: nil)
                    guard synced.foundCredential, synced.registry != before else { return nil }
                    return (synced.registry, synced.switchedExternally)
                }
                if let relinked,
                   let active = relinked.registry.profiles.first(where: { $0.id == relinked.registry.activeProfileID }) {
                    guard generation == agyGeneration, !Task.isCancelled else { return }
                    self.antigravityProfiles = relinked.registry.profiles.map {
                        $0.summary(isCurrent: $0.id == relinked.registry.activeProfileID)
                    }
                    let nextState = await antigravityProvider.replaceActiveContext(
                        accountID: AntigravityQuotaSnapshot.currentAccountID,
                        profileID: active.id,
                        cachedSnapshot: active.lastQuotaSnapshot,
                        requestGuard: self.antigravityRequestGuard,
                        verifiedLoginRevision: relinked.registry.activeLoginRevision
                    )
                    guard generation == agyGeneration, !Task.isCancelled else { return }
                    self.antigravityState = nextState
                    if relinked.switchedExternally && nextState.lastError != .providerRestricted {
                        self.scheduleResetDisplay()
                        return
                    }
                    unverifiedLogin = await antigravityProvider.recoveryBlockedByUnverifiedLogin()
                }
            }
            if unverifiedLogin {
                guard generation == agyGeneration, !Task.isCancelled else { return }
                let message = "检测到 Antigravity 本地登录已变化，无法确认当前登录与受限账号一致。请先在「账号管理」点击「收录当前登录」重新核验身份，再重试手动恢复检查。"
                showAccountError("Antigravity 恢复检查未通过", details: message,
                                 fromManager: accountManagerWindow?.isVisible == true)
                return
            }
            let state = await antigravityProvider.refresh(force: true, recovery: true)
            guard generation == agyGeneration, !Task.isCancelled else { return }
            antigravityState = state
            agyActionStatus = nil
            antigravityRefreshTask = nil
            if state.lastError == nil { rememberAntigravityQuota(state.snapshot) }
            observeAntigravityPace(state.snapshot)
            observeAntigravityNotifications(state.snapshot)
            scheduleResetDisplay()
            publishPopover()
            syncAccountManagerModel()
            if state.lastError != nil {
                let message = "未能确认额度访问已恢复。当前账号仍暂停自动请求。"
                showAccountError("Antigravity 恢复检查未通过", details: message,
                                 fromManager: accountManagerWindow?.isVisible == true)
            }
        }
    }

    func refreshAntigravityQuota(force: Bool = false, cachedOnly: Bool = false) {
        if cachedOnly {
            guard antigravityRefreshTask == nil else { return }
            Task { @MainActor [weak self, antigravityProvider] in
                guard let self else { return }
                let cached = await antigravityProvider.state()
                if cached != self.antigravityState {
                    self.antigravityState = cached
                    self.scheduleResetDisplay()
                    self.publishPopover()
                    self.syncAccountManagerModel()
                }
            }
            return
        }
        guard force || !antigravityManualRefreshOnly else { return }
        guard force || !isAntigravityAutoPollSuspended else { return }
        guard !agyActionBusy else { return }
        guard antigravityRefreshTask == nil else {
            agyManualRefreshPending = agyManualRefreshPending || force
            return
        }
        let generation = agyGeneration
        let automatic = !force
        agyRefreshingAutomatically = automatic
        antigravityRefreshTask = Task { @MainActor [weak self, antigravityProvider] in
            guard let self else { return }
            defer {
                if generation == agyGeneration {
                    antigravityReading = false
                    agyRefreshingAutomatically = false
                    antigravityRefreshTask = nil
                    publishPopover()
                    syncAccountManagerModel()
                    if agyManualRefreshPending && !isAntigravityAutoPollSuspended {
                        agyManualRefreshPending = false
                        refreshAntigravityQuota(force: true)
                    } else {
                        if isAntigravityAutoPollSuspended {
                            agyManualRefreshPending = false
                        }
                        scheduleAntigravityPollTimer()
                    }
                }
            }
            guard generation == agyGeneration, !Task.isCancelled else { return }
            if automatic && isAntigravityAutoPollSuspended { return }
            if await antigravityProvider.shouldRefresh(force: force) {
                guard generation == agyGeneration, !Task.isCancelled else { return }
                if automatic && isAntigravityAutoPollSuspended { return }
                antigravityReading = true
                publishPopover()
            }
            guard generation == agyGeneration, !Task.isCancelled else { return }
            if automatic && isAntigravityAutoPollSuspended { return }
            let result = await antigravityProvider.refresh(force: force)
            guard generation == agyGeneration, !Task.isCancelled else { return }
            antigravityState = result
            if result.lastError == nil {
                rememberAntigravityQuota(result.snapshot)
                observeAntigravityPace(result.snapshot)
                observeAntigravityNotifications(result.snapshot)
            }
            scheduleResetDisplay()
        }
    }

    private func rememberAntigravityQuota(_ snapshot: AntigravityQuotaSnapshot?) {
        guard let snapshot, snapshot.hasQuotaReading, let id = snapshot.profileID,
              let index = antigravityProfiles.firstIndex(where: { $0.id == id }),
              snapshot.fetchedAt >= (antigravityProfiles[index].lastQuotaSnapshot?.fetchedAt ?? .distantPast) else { return }
        antigravityProfiles[index].lastQuotaSnapshot = snapshot
    }

    func restoreCallerWindow(fromManager: Bool) {
        if fromManager || accountManagerWindow?.isVisible == true {
            NSApp.activate(ignoringOtherApps: true)
            accountManagerWindow?.makeKeyAndOrderFront(nil)
        } else {
            show()
        }
    }

    private func confirmRemovalAlert(title: String, informative: String) -> Bool {
        dismissPanel()
        let alert = AppBrand.alert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = informative
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let confirm = alert.addButton(withTitle: "移除")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc func openAccountManager() {
        openSettings(section: .accounts)
    }

    func openSettings(section: AccountManagerModel.SettingsSection? = nil) {
        dismissPanel()
        if accountManagerWindow == nil {
            let model = AccountManagerModel()
            model.selectedSection = section ?? .general

            // General & Appearance
            model.onSetLaunchAtLogin = { [weak self] enabled in self?.setLoginEnabled(enabled) }
            model.onSetPanelAppearance = { [weak self] mode in self?.setPanelAppearance(mode) }
            model.onSetPanelPalette = { [weak self] palette in self?.setPanelPalette(palette) }
            model.onSetAntigravityAutoPoll = { [weak self] enabled in self?.setAntigravityAutoPoll(enabled) }

            // Accounts & Connections
            model.onAddChatGPT = { [weak self] in self?.startAddChatGPTAccount(fromManager: true) }
            model.onSwitchChatGPT = { [weak self] name in self?.switchAccount(name, fromManager: true) }
            model.onToggleChatGPTWake = { [weak self] name, enabled in self?.toggleChatGPTAccountWake(name, enabled: enabled) }
            model.onRenameChatGPT = { [weak self] name in self?.renameChatGPTAccount(name, fromManager: true) }
            model.onRemoveChatGPT = { [weak self] name in self?.removeChatGPTAccount(name, fromManager: true) }

            model.onToggleAntigravityWake = { [weak self] enabled in self?.toggleAntigravityAccountWake(enabled: enabled) }
            model.onRecoverAntigravity = { [weak self] in self?.recoverAntigravityQuota() }
            model.onOpenAntigravityDesktop = { [weak self] in self?.openAntigravityDesktop() }
            model.onContinueAntigravityCLI = { [weak self] in self?.continueAntigravityCLI() }
            model.onAddAntigravity = { [weak self] in self?.startAddAntigravityAccount(fromManager: true) }
            model.onEnrollCurrentAntigravity = { [weak self] in self?.enrollCurrentAntigravity(fromManager: true) }
            model.onSwitchAntigravity = { [weak self] id in self?.switchAntigravityAccount(id, fromManager: true) }
            model.onRenameAntigravity = { [weak self] id in self?.renameAntigravityAccount(id, fromManager: true) }
            model.onRemoveAntigravity = { [weak self] id in self?.removeAntigravityAccount(id, fromManager: true) }

            model.onAddAPI = { [weak self] in self?.startAddAPIConnection(fromManager: true) }
            model.onSwitchAPI = { [weak self] name in self?.switchAccount(name, fromManager: true) }
            model.onRenameAPI = { [weak self] name in self?.editAPIConnectionByName(name, fromManager: true) }
            model.onReapplyAPI = { [weak self] name in self?.reapplyAPIConnectionByName(name, fromManager: true) }
            model.onRemoveAPI = { [weak self] name in self?.removeAPIConnection(name, fromManager: true) }
            model.onSelectMonitoredRoute = { [weak self] id in self?.selectMonitoredRoute(id) }
            model.onSetMonitoredRouteAutomaticChecks = { [weak self] enabled in self?.setMonitoredRouteAutomaticChecks(enabled) }
            model.onSetMonitoredProbeConfig = { [weak self] probeModel, effort in
                self?.setMonitoredProbeConfig(model: probeModel, effort: effort)
            }
            model.onPromptCustomProbeModel = { [weak self] in
                self?.promptCustomMonitoredProbeModel()
            }
            model.onCheckMonitoredRouteNow = { [weak self] in self?.checkEmeraldNow() }
            model.onOpenStatistics = { [weak self] in self?.showEmeraldStatistics() }
            model.onMoveAccount = { [weak self] id, group, direction in
                self?.moveAccount(id, in: group, direction: direction)
            }

            // Desktop Card & Orb
            model.onSetDesktopCardHidden = { [weak self] hidden in self?.desktopCard.setHidden(hidden) }
            model.onSetDesktopCardMode = { [weak self] mode in self?.desktopCard.setMode(mode) }
            model.onSetDesktopCardSize = { [weak self] size in self?.desktopCard.setSize(size) }
            model.onSetDesktopCardOpacity = { [weak self] opacity in self?.desktopCard.setCardOpacity(opacity) }
            model.onSetDesktopCardRestoreOpacityOnHover = { [weak self] restore in self?.desktopCard.setRestoreOpacityOnHover(restore) }
            model.onSetDesktopCardLocked = { [weak self] locked in self?.desktopCard.setLocked(locked) }
            model.onSetDesktopOrbTriggerMode = { [weak self] trigger in self?.desktopCard.setOrbTriggerMode(trigger) }
            model.onSetDesktopOrbDisplayTarget = { [weak self] target in self?.desktopCard.setOrbDisplayTarget(target) }
            model.onSetDesktopAntigravityPool = { [weak self] pool in self?.desktopCard.setAntigravityPool(pool) }
            model.onRefreshDesktopCard = { [weak self] in
                self?.manualRefreshQuota(for: .overview)
            }

            // Wake Schedule
            model.onEditSchedule = { [weak self] in self?.editSchedule() }
            model.onInspectWakePeriod = { [weak self] service, time in
                self?.readExecutionDetails(time: time, service: service)
            }
            model.onSetCodexWakeModel = { [weak self] wakeModel, effort in
                self?.updateCodexWakeModel(model: wakeModel, effort: effort)
            }
            model.onToggleAntigravityPoolWake = { [weak self] pool, enabled in
                self?.toggleAntigravityPoolWake(pool: pool.wakeKey, enabled: enabled)
            }
            model.onSetAntigravityWakeModel = { [weak self] pool, wakeModel in
                self?.setAntigravityWakeModel(pool: pool.wakeKey, model: wakeModel)
            }
            model.onRefreshAntigravityWakeModels = { [weak self] in self?.refreshAntigravityWakeModels() }
            model.onRunManualCodexWake = { [weak self] in self?.wakeNowCodex() }
            model.onRunManualAntigravityWake = { [weak self] in self?.wakeNowAntigravity() }

            // Notifications & Diagnostics
            model.onSetNotificationsEnabled = { [weak self] enabled in self?.setNotificationsEnabled(enabled) }
            model.onSetNotifyLowQuota = { [weak self] enabled in self?.setNotifyLowQuota(enabled) }
            model.onSetNotifyResetRecovery = { [weak self] enabled in self?.setNotifyResetRecovery(enabled) }
            model.onSetNotifyWakeFailures = { [weak self] enabled in self?.setNotifyWakeFailures(enabled) }
            model.onSetNotifyEmeraldOutage = { [weak self] enabled in self?.setNotifyEmeraldOutage(enabled) }
            model.onShowCodexExecutionDetails = { [weak self] in self?.showLatestCodexExecution() }
            model.onShowAntigravityExecutionDetails = { [weak self] in self?.showLatestAntigravityExecution() }
            model.onShowCodexWakeRecords = { [weak self] in self?.readExecutionDetails(time: nil, records: true, service: .codex) }
            model.onShowAntigravityWakeRecords = { [weak self] in self?.readExecutionDetails(time: nil, records: true, service: .antigravity) }
            model.onShowLocalUsageStats = { [weak self] in self?.showLocalUsageStats() }
            model.onShowAbout = { [weak self] in self?.showAbout() }

            model.onOpenMainPanel = { [weak self] in
                self?.accountManagerWindow?.orderOut(nil)
                self?.show()
            }

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "\(AppBrand.name) · 设置"
            window.contentView = NSHostingView(rootView: AccountManagerView(model: model))
            window.contentMinSize = NSSize(width: 740, height: 500)
            window.isReleasedWhenClosed = false
            window.center()
            accountManagerModel = model
            accountManagerWindow = window
        } else if let section {
            accountManagerModel?.selectedSection = section
        }
        syncAccountManagerModel()
        NSApp.activate(ignoringOtherApps: true)
        accountManagerWindow?.makeKeyAndOrderFront(nil)
    }

    private func moveAccount(_ id: String, in group: AccountDisplayGroup, direction: AccountManagerModel.MoveDirection) {
        guard let model = accountManagerModel, !model.isBusy,
              let neighbor = model.moveTarget(for: id, in: group, direction: direction),
              panelModel.swapAccounts(id, with: neighbor, in: group) else { return }
        publishPopover()
        syncAccountManagerModel()
    }

    func syncAccountManagerModel() {
        guard let model = accountManagerModel else { return }
        let manageableIDs = Set(snapshot.deduplicatedCards.map(\.name))
        let cards = panelModel.orderedAccounts(snapshot.cards, by: \.name, in: .chatgpt)
            .filter { manageableIDs.contains($0.name) }
        let connections = panelModel.orderedAccounts(snapshot.apiConnections ?? [], by: \.name, in: .api)

        model.chatgptItems = cards.map { card in
            let custom = card.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = card.email.components(separatedBy: "@").first ?? card.name
            let title = (custom?.isEmpty == false ? custom : nil) ?? fallback
            let isCurrent = snapshot.currentIsAPI != true && snapshot.currentName == card.name
            let windows = card.quota?.windows ?? []
            let five = windows.first { $0.minutes == 300 }?.displayedPercent(updatedAt: card.quota?.updatedAt)
            let week = windows.first { $0.minutes == 10080 }?.displayedPercent(updatedAt: card.quota?.updatedAt)
            let quotaSummary: String
            if let five, let week {
                quotaSummary = String(format: "5h %.0f%% · 每周 %.0f%%", five, week)
            } else if let five {
                quotaSummary = String(format: "5h %.0f%%", five)
            } else if let err = card.quota?.error, !err.isEmpty {
                quotaSummary = "额度读取异常"
            } else {
                quotaSummary = "尚无额度数据"
            }
            let otherCount = max(0, cards.count - 1) + connections.count
            let blockedByActive = isCurrent && otherCount > 0
            return AccountManagerModel.ChatGPTItem(
                id: card.name,
                email: card.email,
                displayName: card.displayName,
                effectiveTitle: title,
                plan: card.plan ?? "",
                isCurrent: isCurrent,
                wakeEnabled: card.active == true,
                quotaSummary: quotaSummary,
                canRemove: !blockedByActive,
                removeDisabledReason: blockedByActive ? "当前正在使用此账号，请先切换到其他账号或 API 后再移除" : nil
            )
        }

        let agyTargets = (snapshot.agyWake?.enabled == true ? snapshot.agyWake?.targets : []) ?? []
        model.agyAvailable = true
        model.canAddChatGPT = snapshot.canAddChatGPT != false
        model.canOpenAntigravityDesktop = AntigravityClientLauncher.desktopApplicationURL() != nil
        model.canAddAntigravity = antigravityStore != nil && antigravityProfiles.count < AntigravityAccountStore.maxProfiles
        model.antigravityStoreEnabled = antigravityStore != nil
        model.antigravityWakeEnabled = !agyTargets.isEmpty
        model.antigravityProviderRestricted = antigravityState?.lastError == .providerRestricted
        let now = Date()
        func agySummaryText(for snap: AntigravityQuotaSnapshot?, fallback: String, historical: Bool = false) -> String {
            guard let snap else { return fallback }
            let readingTime = historical ? snap.fetchedAt : now
            let geminiPct = AntigravityPool.gemini.group(in: snap)?.primaryBucket("5h")?.displayedPercent(fetchedAt: snap.fetchedAt, now: readingTime)
            let claudePct = AntigravityPool.claudeGPT.group(in: snap)?.primaryBucket("5h")?.displayedPercent(fetchedAt: snap.fetchedAt, now: readingTime)
            var poolParts: [String] = []
            if let geminiPct { poolParts.append(String(format: "Gemini 5h %.0f%%", geminiPct)) }
            if let claudePct { poolParts.append(String(format: "Claude 5h %.0f%%", claudePct)) }
            return poolParts.isEmpty ? fallback : poolParts.joined(separator: " · ")
        }
        let activeAgySnap = antigravityState?.usableSnapshot
        let unlinkedQuota = activeAgySnap?.isUnlinked == true
        if let snap = activeAgySnap {
            model.antigravityQuotaSummary = agySummaryText(for: snap, fallback: "当前会话只读监控中")
        } else {
            model.antigravityQuotaSummary = AntigravityQuotaPresentation(state: antigravityState, isRefreshing: antigravityReading).emptyListMessage
        }
        model.antigravityItems = panelModel.orderedAccounts(antigravityProfiles, by: \.id, in: .antigravity).map { profile in
            let summary: String
            if profile.isCurrent, !unlinkedQuota, activeAgySnap?.hasQuotaReading == true {
                summary = model.antigravityQuotaSummary
            } else if let snap = profile.lastQuotaSnapshot, snap.hasQuotaReading {
                summary = agySummaryText(for: snap, fallback: "已缓存", historical: true) + " · 上次刷新 " + QuotaDisplayTime.compactTimestamp(snap.fetchedAt)
            } else {
                summary = profile.isCurrent && !unlinkedQuota ? model.antigravityQuotaSummary : "暂无历史额度"
            }
            let blockedByActive = profile.isCurrent && antigravityProfiles.count > 1
            return AccountManagerModel.AntigravityItem(
                id: profile.id,
                email: profile.email,
                effectiveTitle: profile.effectiveTitle,
                isCurrent: profile.isCurrent,
                wakeEnabled: profile.isCurrent && model.antigravityWakeEnabled,
                quotaSummary: summary,
                canRemove: !blockedByActive,
                removeDisabledReason: blockedByActive ? "当前正在使用此账号，请先切换到其他账号后再移除" : nil
            )
        }

        model.monitoredRouteID = monitoredConnection?.name ?? ""
        model.monitoredRouteTitle = monitoredConnection?.title ?? ""
        model.monitoredRouteAutomaticChecks = emeraldHealthMonitor.enabled
        model.canCheckMonitoredRouteNow = emeraldHealthMonitor.snapshot().canCheck
        model.monitoredProbeModel = monitoredConnection?.probeModel ?? ""
        model.monitoredProbeEffort = monitoredConnection?.probeReasoningEffort ?? ""
        model.monitoredProbeModelOptions = monitoredConnection?.availableProbeModels ?? []
        model.apiItems = connections.map { connection in
            let isCurrent = snapshot.currentIsAPI == true && snapshot.currentName == connection.name
            let presentation = apiHealthPresentation(for: connection)
            let healthState: AccountManagerModel.APIItem.HealthState = {
                switch presentation.phase {
                case .verified: return .ok
                case .failed: return .failed
                case .detecting: return .checking
                case .unverified: return .idle
                }
            }()
            let otherCount = cards.count + max(0, connections.count - 1)
            let blockedByActive = isCurrent && otherCount > 0
            return AccountManagerModel.APIItem(
                id: connection.name,
                title: connection.title,
                url: connection.url ?? connection.host,
                isCurrent: isCurrent,
                healthLabel: presentation.phase.label,
                healthState: healthState,
                canRemove: !blockedByActive,
                removeDisabledReason: blockedByActive ? "当前正在使用此 API，请先切换到其他账号后再移除" : nil
            )
        }

        // General & Appearance
        model.launchAtLogin = snapshot.launchAtLogin
        model.updatingLogin = updatingLogin
        model.panelAppearance = panelAppearance
        model.panelPalette = panelModel.palette
        model.antigravityAutoPoll = !antigravityManualRefreshOnly

        // Desktop Card & Orb
        model.desktopCardHidden = desktopCard.isHidden
        model.desktopCardMode = desktopCard.mode
        model.desktopCardSize = desktopCard.size
        model.desktopCardOpacity = desktopCard.cardOpacity
        model.desktopCardRestoreOpacityOnHover = desktopCard.restoreOpacityOnHover
        model.desktopCardLocked = desktopCard.isLocked
        model.desktopOrbTriggerMode = desktopCard.orbTriggerMode
        model.desktopOrbDisplayTarget = desktopCard.orbDisplayTarget
        model.desktopAntigravityPool = desktopCard.antigravityPool

        // Wake Schedule
        let data = panelModel.data
        model.wakeTimes = data.wakeTimes
        model.disabledWakeTimes = Set(snapshot.disabledTargetTimes ?? [])
        model.wakeZoneLabel = data.wakeZoneLabel
        model.wakeTargetSummary = snapshot.target
        model.powerMessage = snapshot.powerMessage
        model.savingSchedule = updatingSchedule
        model.canEditSchedule = !updatingSchedule && data.wakeZone != nil
        model.waking = waking
        model.readingDetails = readingDetails
        model.codexWakePeriods = data.wakeTimes.map { time in
            let p = data.period(time, for: .codex)
            return AccountManagerModel.WakePeriodItem(id: "codex-\(time)", time: time, state: p.state, text: p.text, details: p.details)
        }
        model.antigravityWakePeriods = data.wakeTimes.map { time in
            let p = data.period(time, for: .antigravity)
            return AccountManagerModel.WakePeriodItem(id: "agy-\(time)", time: time, state: p.state, text: p.text, details: p.details)
        }
        model.codexWakeModel = snapshot.codexWakeModel
        model.codexWakeEffort = snapshot.codexWakeReasoningEffort
        model.codexWakeModelLabel = data.codexWakeModelLabel
        model.codexWakeEffortLabel = data.codexWakeEffortLabel
        model.recommendedCodexWakeModel = snapshot.recommendedCodexWakeModel ?? snapshot.effectiveCodexWakeModel
        model.codexWakeModelOptions = data.codexWakeModelOptions
        model.codexWakeAvailableEfforts = data.codexWakeAvailableEfforts
        model.updatingCodexWakeModel = updatingCodexWakeModel
        model.updatingCodexWakeAccount = updatingAccountName
        model.canRunManualCodexWake = !waking && !readingDetails && !refreshingQuota && snapshot.cards.contains { $0.active == true }
        let hasAgyTargets = snapshot.agyWake?.enabled == true && !(snapshot.agyWake?.targets.isEmpty ?? true)
        model.canRunManualAntigravityWake = !waking && !readingDetails && !antigravityReading && hasAgyTargets
        model.activeAntigravityTitle = data.activeAntigravityProfile?.effectiveTitle
        let currentAgyID = AntigravityQuotaSnapshot.currentAccountID
        model.antigravityPoolWakeItems = AntigravityPool.allCases.map { pool in
            let saved = data.wakeModel(pool)
            let key = "\(currentAgyID):\(pool.wakeKey)"
            let modelKey = "\(key):model"
            return AccountManagerModel.AntigravityPoolWakeItem(
                pool: pool,
                title: pool.title,
                enabled: saved != nil,
                configuredModel: data.configuredAntigravityWakeModel(for: pool),
                effectiveModelLabel: data.antigravityWakeModelLabel(for: pool),
                recommendedModel: data.recommendedAntigravityWakeModel(for: pool),
                options: data.antigravityWakeModelOptions(for: pool),
                isBusy: updatingAgyWakeKey == key || updatingAgyWakeKey == modelKey || refreshingAgyWakeModels
            )
        }
        model.antigravityWakeModelsCached = snapshot.agyWake?.modelsUpdatedAt != nil
        model.refreshingAntigravityWakeModels = refreshingAgyWakeModels
        model.updatingAntigravityWake = updatingAgyWakeKey != nil || agyActionBusy

        // Notifications
        let notif = notificationManager.settings
        model.notificationsEnabled = notif.enabled
        model.notifyLowQuota = notif.lowQuota
        model.notifyResetRecovery = notif.resetRecovery
        model.notifyWakeFailures = notif.wakeFailures
        model.notifyEmeraldOutage = notif.emeraldOutage

        let busy = authorizing || switchingAccount != nil || updatingAccount || agyActionStatus != nil || updatingAgyWakeKey != nil || renamingAccount != nil || switchingAntigravityID != nil
        model.isBusy = busy
        if authorizing {
            model.statusBanner = "正在等待浏览器完成账号授权…"
        } else if switchingAccount != nil {
            model.statusBanner = "正在切换 Codex 当前连接…"
        } else if let agyActionStatus {
            model.statusBanner = agyActionStatus
        } else if let agyFeedbackMessage {
            model.statusBanner = agyFeedbackMessage
        } else if updatingAccount || updatingAgyWakeKey != nil {
            model.statusBanner = "正在保存唤醒配置…"
        } else {
            model.statusBanner = nil
        }
    }

    func reapplyAPIConnectionByName(_ name: String, fromManager: Bool = false) {
        guard switchingAccount == nil, !authorizing,
              snapshot.currentIsAPI == true, name == snapshot.currentName,
              let connection = snapshot.apiConnections?.first(where: { $0.name == name }) else { return }
        dismissPanel()
        let alert = reapplyAPIAlert(connection)
        if alert.runModal() == .alertFirstButtonReturn {
            switchAccount(name, intent: .reapplyConfiguration, fromManager: fromManager)
        } else {
            restoreCallerWindow(fromManager: fromManager)
        }
    }

    func reapplyAPIAlert(_ connection: APIConnection) -> NSAlert {
        let alert = AppBrand.alert()
        alert.messageText = "重新应用“" + connection.title + "”的配置？"
        alert.informativeText = "这会重新写入 Codex 配置。正在运行的 Codex CLI 或外部客户端会话可能需要重新打开才能加载该配置。"
        alert.addButton(withTitle: "重新应用配置")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        return alert
    }

    func apiDetailsAlert(_ connection: APIConnection) -> (alert: NSAlert, name: NSTextField, address: NSTextField) {
        let alert = AppBrand.alert()
        alert.messageText = "API 连接详情"
        alert.informativeText = "已选择表示 Codex 配置已选用该提供方。API 可用性需要通过实际请求确认。使用 CC Switch 的共享提供方时，关闭并重新打开原对话标签页可加载新配置。若提示提供方不同，可从上一条已完成的回复创建分支。"
        let name = NSTextField(string: connection.displayName ?? "")
        name.placeholderString = connection.defaultTitle
        name.setAccessibilityLabel("API 显示名称")
        name.frame = NSRect(x: 0, y: 53, width: 324, height: 23)
        let address = NSTextField(string: connection.url ?? connection.host)
        address.isEditable = false
        address.isSelectable = true
        address.cell?.usesSingleLineMode = true
        address.setAccessibilityLabel("API 基础地址")
        address.frame = NSRect(x: 0, y: 3, width: 324, height: 23)
        let nameLabel = NSTextField(labelWithString: "显示名称（留空使用默认名称）")
        nameLabel.frame = NSRect(x: 0, y: 78, width: 324, height: 17)
        let addressLabel = NSTextField(labelWithString: "API 基础地址")
        addressLabel.frame = NSRect(x: 0, y: 28, width: 324, height: 17)
        let inputs = NSView(frame: NSRect(x: 0, y: 0, width: 324, height: 98))
        [nameLabel, name, addressLabel, address].forEach { inputs.addSubview($0) }
        name.nextKeyView = address
        alert.accessoryView = inputs
        alert.addButton(withTitle: "保存名称")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = name
        return (alert, name, address)
    }

    func editAPIConnectionByName(_ id: String, fromManager: Bool = false) {
        guard switchingAccount == nil, !authorizing,
              let connection = snapshot.apiConnections?.first(where: { $0.name == id }) else { return }
        dismissPanel()
        let form = apiDetailsAlert(connection)
        guard form.alert.runModal() == .alertFirstButtonReturn else { restoreCallerWindow(fromManager: fromManager); return }
        backend("api-rename", arguments: ["--account", id, "--display-name=" + form.name.stringValue]) { code, output in
            guard code == 0, let updated = try? JSONDecoder().decode(APIConnection.self, from: Data(output.utf8)) else {
                self.showAccountError("API 名称未保存", details: code == 0 ? "无法确认保存结果。" : output, fromManager: fromManager)
                return
            }
            self.identityGeneration += 1
            self.updateAPIConnection(updated)
            self.render()
            self.syncAccountManagerModel()
            self.restoreCallerWindow(fromManager: fromManager)
        }
    }

    func removeAPIConnection(_ name: String, fromManager: Bool = false) {
        guard !authorizing, switchingAccount == nil, !updatingAccount,
              let connection = snapshot.apiConnections?.first(where: { $0.name == name }) else { return }
        guard confirmRemovalAlert(
            title: "移除 API 连接“\(connection.title)”？",
            informative: "将删除本地保存的连接地址和密钥文件；此操作不会修改远端服务商配置。"
        ) else {
            restoreCallerWindow(fromManager: fromManager)
            return
        }
        authorizing = true
        syncAccountManagerModel()
        backend("api-remove", arguments: ["--account", name]) { code, output in
            self.authorizing = false
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(Snapshot.self, from: data) {
                self.identityGeneration += 1
                self.snapshot = updated
                self.render()
                self.syncAccountManagerModel()
                self.restoreCallerWindow(fromManager: fromManager)
            } else {
                self.syncAccountManagerModel()
                self.showAccountError("无法移除 API 连接", details: output.isEmpty ? "请稍后重试。" : output, fromManager: fromManager)
            }
        }
    }

    func removeChatGPTAccount(_ name: String, fromManager: Bool = false) {
        guard !authorizing, switchingAccount == nil, !updatingAccount,
              let card = snapshot.cards.first(where: { $0.name == name }) else { return }
        let label = card.displayName ?? card.email
        guard confirmRemovalAlert(
            title: "移除 ChatGPT 账号“\(label)”？",
            informative: "\(card.email)\n将从 LimitArc 移除该独立登录配置、本地额度缓存及自动唤醒设置；不会影响已记录的历史统计或 OpenAI 账号本身。"
        ) else {
            restoreCallerWindow(fromManager: fromManager)
            return
        }
        updatingAccount = true
        updatingAccountName = name
        syncAccountManagerModel()
        backend("account-remove", arguments: ["--account", name]) { code, output in
            self.updatingAccount = false
            self.updatingAccountName = nil
            if code == 0, let data = output.data(using: .utf8),
               let updated = try? JSONDecoder().decode(Snapshot.self, from: data) {
                self.identityGeneration += 1
                self.accountFeedback.removeValue(forKey: name)
                self.snapshot = updated
                self.render()
                self.syncAccountManagerModel()
                self.restoreCallerWindow(fromManager: fromManager)
            } else {
                self.syncAccountManagerModel()
                self.showAccountError("无法移除 ChatGPT 账号", details: output.isEmpty ? "请稍后重试。" : output, fromManager: fromManager)
            }
        }
    }

    private func updateAPIConnection(_ connection: APIConnection) {
        guard var connections = snapshot.apiConnections else { refresh(); return }
        var updated = connection
        if let index = connections.firstIndex(where: { $0.name == connection.name }) {
            if updated.availableProbeModels == nil {
                updated.availableProbeModels = connections[index].availableProbeModels
            }
            connections[index] = updated
        } else {
            connections.append(updated)
        }
        snapshot.apiConnections = connections
    }

    func setMonitoredProbeConfig(model probeModel: String, effort: String) {
        guard let connection = monitoredConnection else { return }
        backend("api-probe-config", arguments: [
            "--account", connection.name,
            "--probe-model=" + probeModel,
            "--probe-effort=" + effort,
        ]) { code, output in
            guard code == 0, let updated = try? JSONDecoder().decode(APIConnection.self, from: Data(output.utf8)) else {
                self.showAccountError("检测模型设置未保存", details: code == 0 ? "无法确认保存结果。" : output, fromManager: true)
                return
            }
            self.identityGeneration += 1
            self.updateAPIConnection(updated)
            self.render()
            self.syncAccountManagerModel()
        }
    }

    func promptCustomMonitoredProbeModel() {
        guard let connection = monitoredConnection else { return }
        guard let newValue = AppBrand.promptSingleLineText(
            title: "自定义检测模型",
            informative: "仅用于“\(connection.title)”的健康检测，不修改 Codex 默认模型。留空则跟随默认模型。",
            initialValue: connection.probeModel ?? "",
            placeholder: "例如 gpt-6.1-terra",
            accessibilityLabel: "自定义检测模型"
        ) else {
            restoreCallerWindow(fromManager: true)
            return
        }
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let levels = connection.availableProbeModels?.first(where: { $0.id == trimmed })?.reasoningLevels ?? []
        let currentEffort = connection.probeReasoningEffort ?? ""
        let nextEffort = (levels.isEmpty || currentEffort.isEmpty || levels.contains(currentEffort)) ? currentEffort : ""
        setMonitoredProbeConfig(model: trimmed, effort: nextEffort)
        restoreCallerWindow(fromManager: true)
    }


    func renameChatGPTAccount(_ name: String, fromManager: Bool = false) {
        guard renamingAccount == nil, !authorizing, switchingAccount == nil,
              let account = snapshot.cards.first(where: { $0.name == name }) else { return }
        dismissPanel()
        guard let newValue = AppBrand.promptSingleLineText(
            title: "自定义用户名",
            informative: account.email + "\n最多 40 个字符。留空恢复邮箱用户名；不改变登录身份、定时或额度。",
            initialValue: account.displayName ?? "",
            placeholder: account.email.components(separatedBy: "@").first,
            accessibilityLabel: "自定义用户名"
        ) else { restoreCallerWindow(fromManager: fromManager); return }
        renamingAccount = name
        render()
        syncAccountManagerModel()
        backend("account-rename", arguments: ["--account", name, "--display-name=" + newValue]) { code, output in
            self.renamingAccount = nil
            if code == 0, let data = output.data(using: .utf8),
               let result = try? JSONDecoder().decode(AccountDisplayName.self, from: data),
               let index = self.snapshot.cards.firstIndex(where: { $0.name == result.name }) {
                self.snapshot.cards[index].displayName = result.displayName
            } else {
                let failure = AppBrand.alert()
                failure.messageText = "用户名未保存"
                failure.informativeText = code == 0 ? "无法确认保存结果，请重新打开面板。" : output
                failure.runModal()
            }
            self.render()
            self.syncAccountManagerModel()
            self.restoreCallerWindow(fromManager: fromManager)
        }
    }

    enum SwitchIntent { case switchConnection, saveAndSwitch, reapplyConfiguration }

    func switchAccount(_ name: String, intent: SwitchIntent = .switchConnection, confirmed: Bool = false, fromManager: Bool = false) {
        guard switchingAccount == nil, !authorizing,
              intent != .switchConnection || name != snapshot.currentName else { return }
        switchingAccount = name
        switchSuccessTimer?.invalidate()
        switchSuccessTimer = nil
        connectionSwitchError = nil
        let wasAPI = snapshot.currentIsAPI == true
        identityGeneration += 1
        message = ""
        render()
        syncAccountManagerModel()
        loginBridge.select(name, root: root, python: python, reapply: intent == .reapplyConfiguration, confirmed: confirmed) { code, output in
            self.switchingAccount = nil
            self.identityGeneration += 1
            let value = code == 0 ? try? JSONDecoder().decode(AccountSelection.self, from: Data(output.utf8)) : nil
            if value?.requiresConfirmation == true, !confirmed {
                self.dismissPanel()
                let alert = AppBrand.alert()
                alert.alertStyle = .warning
                alert.messageText = "Codex 正在执行任务"
                alert.informativeText = "切换连接可能影响当前任务。你可以等任务结束后再切换。"
                alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                alert.addButton(withTitle: "仍然切换")
                if alert.runModal() == .alertSecondButtonReturn {
                    self.switchAccount(name, intent: intent, confirmed: true, fromManager: fromManager)
                } else {
                    self.render()
                    self.syncAccountManagerModel()
                    self.restoreCallerWindow(fromManager: fromManager)
                }
                return
            }
            if let value, value.currentName == name, let message = value.currentMessage {
                var updated = self.snapshot
                updated.currentName = value.currentName
                updated.currentEmail = value.currentEmail
                updated.currentMessage = message
                updated.currentIsAPI = value.currentIsAPI
                if let quota = value.quota,
                   let index = updated.cards.firstIndex(where: { $0.name == value.currentName }) {
                    updated.cards[index].quota = quota
                }
                self.snapshot = updated
                self.lastSwitchNeedsReopenHint = wasAPI || value.currentIsAPI == true
                if intent != .reapplyConfiguration {
                    self.switchSuccessTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self = self] _ in
                        self?.switchSuccessTimer = nil
                        self?.render()
                    }
                }
            } else {
                let title = intent == .reapplyConfiguration ? "API 配置未重新应用" : "账号切换未完成"
                let details = code == 0 ? "无法确认切换结果，请刷新账户。" : output
                self.connectionSwitchError = details
                self.showAccountError(title, details: details, fromManager: fromManager)
            }
            self.render()
            self.syncAccountManagerModel()
            self.refresh()
            self.refreshQuota(currentOnly: true)
        }
    }


    func startAddChatGPTAccount(fromManager: Bool = false) {
        guard !authorizing, switchingAccount == nil else { return }
        dismissPanel()
        authorizing = true
        render()
        syncAccountManagerModel()
        backend("add") { code, output in
            self.authorizing = false
            if code != 0 {
                self.showAccountError("无法添加 ChatGPT 账号", details: output, fromManager: fromManager)
            }
            self.render()
            self.syncAccountManagerModel()
            self.refresh()
            if code == 0 {
                self.refreshQuota(force: true)
                self.restoreCallerWindow(fromManager: fromManager)
            }
        }
    }

    func apiConnectionAlert() -> (alert: NSAlert, url: NSTextField, key: NSSecureTextField, name: NSTextField) {
        let alert = AppBrand.alert()
        alert.messageText = "添加 API 连接"
        alert.informativeText = "输入兼容 OpenAI Responses API 的基础地址和密钥。两个输入框均可用 ⌘V 粘贴。"
        let url = NSTextField(string: "")
        url.placeholderString = "https://example.com/v1"
        url.setAccessibilityLabel("API 地址")
        let key = NSSecureTextField(string: "")
        key.placeholderString = "API Key"
        key.setAccessibilityLabel("API 密钥")
        let name = NSTextField(string: "")
        name.placeholderString = "例如团队 API"
        name.setAccessibilityLabel("API 显示名称（可选）")
        let inputs = NSView(frame: NSRect(x: 0, y: 0, width: 304, height: 148))
        let urlLabel = NSTextField(labelWithString: "API 地址")
        urlLabel.frame = NSRect(x: 0, y: 128, width: 304, height: 17)
        url.frame = NSRect(x: 0, y: 103, width: 304, height: 23)
        let keyLabel = NSTextField(labelWithString: "API 密钥")
        keyLabel.frame = NSRect(x: 0, y: 78, width: 304, height: 17)
        key.frame = NSRect(x: 0, y: 53, width: 304, height: 23)
        let nameLabel = NSTextField(labelWithString: "显示名称（可选）")
        nameLabel.frame = NSRect(x: 0, y: 28, width: 304, height: 17)
        name.frame = NSRect(x: 0, y: 3, width: 304, height: 23)
        [urlLabel, url, keyLabel, key, nameLabel, name].forEach { inputs.addSubview($0) }
        url.nextKeyView = key
        key.nextKeyView = name
        alert.accessoryView = inputs
        alert.addButton(withTitle: "保存并切换")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = url
        return (alert, url, key, name)
    }

    func startAddAPIConnection(fromManager: Bool = false) {
        guard !authorizing, switchingAccount == nil else { return }
        dismissPanel()
        let form = apiConnectionAlert()
        guard form.alert.runModal() == .alertFirstButtonReturn else { restoreCallerWindow(fromManager: fromManager); return }
        let url = form.url.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = form.key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        form.key.stringValue = ""
        guard !url.isEmpty, !key.isEmpty, url.utf8.count <= 2048, key.utf8.count <= 4096,
              let input = try? JSONEncoder().encode(["url": url, "key": key, "displayName": form.name.stringValue]) else {
            showAccountError("无法保存 API 连接", details: "请输入有效的 API 地址和密钥。", fromManager: fromManager)
            return
        }
        authorizing = true
        render()
        syncAccountManagerModel()
        backend("api-add", input: input) { code, output in
            self.authorizing = false
            guard code == 0, let connection = try? JSONDecoder().decode(APIConnection.self, from: Data(output.utf8)) else {
                self.showAccountError("无法保存 API 连接", details: code == 0 ? "无法确认连接已保存。" : output, fromManager: fromManager)
                self.render()
                self.syncAccountManagerModel()
                return
            }
            self.updateAPIConnection(connection)
            self.switchAccount(connection.name, intent: .saveAndSwitch, fromManager: fromManager)
            self.restoreCallerWindow(fromManager: fromManager)
        }
    }

    func reportOperationIssue(_ title: String, details: String) {
        if let errorReporter {
            errorReporter(title, details)
        } else {
            showAccountError(title, details: details)
        }
    }

    func showAccountError(_ title: String, details: String, fromManager: Bool = false) {
        dismissPanel()
        let alert = AppBrand.alert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        restoreCallerWindow(fromManager: fromManager)
    }

    func toggleChatGPTAccountWake(_ name: String, enabled: Bool) {
        guard !updatingAccount else { return }
        updatingAccount = true
        updatingAccountName = name
        render()
        syncAccountManagerModel()
        backend(enabled ? "account-on" : "account-off", arguments: ["--account", name]) { code, output in
            self.updatingAccount = false
            self.updatingAccountName = nil
            if code == 0 {
                if let index = self.snapshot.cards.firstIndex(where: { $0.name == name }) {
                    self.snapshot.cards[index].active = enabled
                }
                self.accountFeedback[name] = enabled ? "已保存：自动唤醒已开启" : "已保存：自动唤醒已关闭"
            } else {
                self.accountFeedback[name] = "保存失败，已恢复原状态"
                let alert = AppBrand.alert()
                alert.messageText = "定时设置未保存"
                alert.informativeText = "请重新打开面板后重试。"
                alert.runModal()
            }
            self.render()
            self.syncAccountManagerModel()
            self.refresh()
        }
    }

}
