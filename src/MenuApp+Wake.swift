import AppKit

extension MenuApp {
    @objc func showLatestCodexExecution() { readExecutionDetails(time: nil, records: false, service: .codex) }

    @objc func showLatestAntigravityExecution() { readExecutionDetails(time: nil, records: false, service: .antigravity) }

    @objc func showLocalUsageStats() {
        guard !readingDetails else { return }
        let fromSettings = accountManagerWindow?.isVisible == true && !popover.isShown
        readingDetails = true
        render()
        syncAccountManagerModel()
        backend("usage-stats", arguments: ["--days", "7"]) { code, output in
            self.readingDetails = false
            self.render()
            self.syncAccountManagerModel()
            self.popover.performClose(nil)
            let alert = self.executionAlert(
                title: "Codex 本地用量统计",
                details: code == 0 ? output : "暂时无法读取本地用量统计，请稍后重试。"
            )
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            self.restoreCallerWindow(fromManager: fromSettings)
        }
    }

    func executionAlert(title: String, details: String) -> NSAlert {
        let alert = AppBrand.alert()
        alert.messageText = title
        alert.addButton(withTitle: "关闭")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 360))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        text.string = details
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.maxSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        alert.accessoryView = scroll
        return alert
    }

    func wakePreviewAlert(_ preview: WakeActionPreview) -> NSAlert {
        let alert = executionAlert(title: preview.title, details: preview.details)
        alert.informativeText = "请求成功与额度窗口变化分别核验。执行前将再次检查条件。"
        if preview.showAction {
            let action = alert.addButton(withTitle: preview.time == nil ? "运行一次" : "重试唤醒")
            action.keyEquivalent = ""
            action.isEnabled = preview.canRun && !waking
            action.toolTip = preview.canRun ? "只向已通过额度检查的账户发送请求" : "当前不满足执行条件，请查看下方原因"
        }
        return alert
    }

    func readExecutionDetails(time: String?, records: Bool = false, service: PanelService? = nil) {
        if let time = time { previewWakeAction(time: time, service: service); return }
        guard !readingDetails else { return }
        let fromSettings = accountManagerWindow?.isVisible == true && !popover.isShown
        let isAntigravity = (service ?? selectedService) == .antigravity
        let actionName: String
        let alertTitle: String
        if isAntigravity {
            actionName = records ? "agy-wake-records" : "agy-execution-details"
            alertTitle = records ? "Antigravity 唤醒记录" : "Antigravity 最近执行详情"
        } else {
            actionName = records ? "wake-records" : "execution-details"
            alertTitle = records ? "唤醒记录" : "最近执行详情"
        }
        readingDetails = true
        render()
        syncAccountManagerModel()
        backend(actionName) { code, output in
            self.readingDetails = false
            self.render()
            self.syncAccountManagerModel()
            self.popover.performClose(nil)
            let alert = self.executionAlert(title: alertTitle,
                                           details: code == 0 ? output : "暂时无法读取执行记录，请稍后重试。")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            self.restoreCallerWindow(fromManager: fromSettings)
        }
    }

    func bankedResetDetails(for account: AccountCard) -> BankedResetDetails? {
        guard let resets = account.bankedReset else { return nil }
        return BankedResetDetails(plan: account.plan ?? "", snapshot: resets,
            openOfficialUsage: { [weak self] in self?.openOfficialResetUsage(email: account.email) },
            useReset: resets.accountID == nil ? nil : { [weak self] in self?.prepareBankedReset(account) })
    }

    private func prepareBankedReset(_ account: AccountCard) {
        guard !handlingBankedReset, let accountID = account.bankedReset?.accountID else { return }
        handlingBankedReset = true
        dismissPanel()
        let target = ["--account", account.name, "--account-id=\(accountID)"]
        backend("banked-reset", arguments: ["--reset-card", "preview"] + target) { code, output in
            guard code == 0, let data = output.data(using: .utf8),
                  let preview = try? JSONDecoder().decode(BankedResetConfirmation.self, from: data),
                  preview.email == account.email else {
                self.finishBankedReset(message: "无法准备重置卡",
                                       details: code == 0 ? "账户已变化，请刷新后重试。" : output)
                return
            }
            let alert = AppBrand.alert()
            alert.alertStyle = .warning
            alert.messageText = preview.retry ? "核对上次重置操作？" : "使用一张重置卡？"
            let expiry = preview.expiresAt.map { BankedResetDetails.timestamp($0) + " 到期" } ?? "无到期时间"
            let coverage = BankedResetDetails.coverage(preview.coveredLimits)
            let explanation = preview.retry
                ? "将重新提交同一张卡的原请求。如果上次未完成，本次可能完成该重置。"
                : "若账户当前有符合条件的额度，使用后将扣除这张卡。"
            alert.informativeText = "\(preview.email)\n完整重置 · \(coverage)\n\(expiry)\n\n\(explanation)"
            alert.addButton(withTitle: "取消")
            let confirm = alert.addButton(withTitle: preview.retry ? "核对原请求" : "确认使用")
            confirm.hasDestructiveAction = true
            confirm.keyEquivalent = ""
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else {
                self.handlingBankedReset = false
                self.show()
                return
            }
            var args = ["--reset-card", "confirm", "--token", preview.token] + target
            if preview.retry { args.append("--retry") }
            self.backend("banked-reset", arguments: args) { code, output in
                guard code == 0, let data = output.data(using: .utf8),
                      let result = try? JSONDecoder().decode(BankedResetOutcome.self, from: data) else {
                    self.finishBankedReset(message: "无法确认重置结果", details: output)
                    return
                }
                if let index = self.snapshot.cards.firstIndex(where: {
                    $0.name == account.name && $0.email == account.email && $0.bankedReset?.accountID == accountID
                }) {
                    if let quota = result.quota { self.snapshot.cards[index].quota = quota }
                    if let balance = result.bankedReset, balance.accountID == accountID {
                        self.snapshot.cards[index].bankedReset = balance
                    }
                }
                let message: String
                switch result.outcome {
                case "reset", "alreadyRedeemed": message = "重置卡已使用"
                case "nothingToReset": message = "当前没有符合条件的额度"
                case "noCredit": message = "该重置卡已不可用"
                default: message = "使用结果待核对"
                }
                var details = account.email
                if result.outcome == "unknown" {
                    details += "\n可从重置卡中核对同一笔操作。"
                }
                if result.quota == nil || !result.balanceRead {
                    details += "\n额度或卡片余额暂未核实，请稍后刷新。"
                }
                self.finishBankedReset(message: message, details: details)
            }
        }
    }

    private func finishBankedReset(message: String, details: String) {
        let alert = AppBrand.alert()
        alert.messageText = message
        alert.informativeText = details
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        handlingBankedReset = false
        render()
        show()
    }

    private func openOfficialResetUsage(email: String) {
        guard let url = URL(string: "https://chatgpt.com/codex/settings/usage") else { return }
        if Set(snapshot.cards.map(\.email)).count > 1 {
            panelModel.open(.main)
            let alert = AppBrand.alert()
            alert.messageText = "在浏览器中查看重置卡"
            alert.informativeText = "请在官方页面确认浏览器登录的是 \(email)。"
            alert.addButton(withTitle: "打开官方页面")
            alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSWorkspace.shared.open(url)
    }


    @objc func editSchedule() {
        guard !updatingSchedule, let zoneName = snapshot.targetTimezone,
              let zone = TimeZone(identifier: zoneName) else { return }
        let fromSettings = accountManagerWindow?.isVisible == true && !popover.isShown
        let returnPage = panelModel.selection.page
        dismissPanel()
        let alert = AppBrand.alert()
        alert.messageText = "每日唤醒时间"
        alert.informativeText = "时区：" + zoneName + "\nMac 将提前 1 分钟唤醒。保存已过的时间可能在下次检查时执行今日任务。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = zone
        formatter.dateFormat = "HH:mm"
        let configured = snapshot.targetTimes ?? snapshot.targetTime.map { [$0] } ?? []
        let firstUse = configured.isEmpty
        if firstUse { alert.informativeText = "时区：\(zoneName)\n设置时间并勾选要启用的时段。自动唤醒默认关闭。" }
        let now = Date()
        let times = firstUse ? [formatter.string(from: now), formatter.string(from: now + 3600)] : configured
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: CGFloat(times.count) * 40))
        var pickers: [NSDatePicker] = []
        var checks: [NSButton] = []
        for (index, time) in times.enumerated() {
            let y = CGFloat(times.count - index - 1) * 40
            let label = NSButton(checkboxWithTitle: "时段 \(index + 1)", target: nil, action: nil)
            label.state = firstUse || (snapshot.disabledTargetTimes ?? []).contains(time) ? .off : .on
            checks.append(label)
            label.frame = NSRect(x: 0, y: y + 5, width: 60, height: 20)
            container.addSubview(label)
            let picker = NSDatePicker(frame: NSRect(x: 72, y: y, width: 180, height: 30))
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = .hourMinute
            picker.timeZone = zone
            picker.locale = Locale(identifier: "en_GB")
            picker.dateValue = formatter.date(from: time) ?? Date()
            container.addSubview(picker)
            pickers.append(picker)
        }
        alert.accessoryView = container
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            restoreCallerWindow(fromManager: fromSettings)
            if !fromSettings { panelModel.open(returnPage) }
            return
        }
        let values = pickers.map { formatter.string(from: $0.dateValue) }
        let disabled = values.enumerated().filter { checks[$0.offset].state == .off }.map { $0.element }
        saveSchedule(times: values, disabled: disabled, returnPage: returnPage, fromSettings: fromSettings)
    }

    func saveSchedule(times: [String], disabled: [String], returnPage: PopoverPage = .main, fromSettings: Bool = false) {
        updatingSchedule = true
        render()
        syncAccountManagerModel()
        backend("schedule-set", arguments: ["--time", times.joined(separator: ","), "--disabled", disabled.joined(separator: ",")]) { code, output in
            self.updatingSchedule = false
            self.message = output.isEmpty ? (code == 0 ? "定时已保存。" : "定时设置未保存。") : output
            self.refresh()
            self.render()
            self.syncAccountManagerModel()
            if code != 0 {
                self.reportOperationIssue("定时设置未保存", details: self.message)
            } else {
                let parts = output.split(separator: "\n", maxSplits: 1).map(String.init)
                if parts.count > 1, !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.reportOperationIssue("定时已保存 · 电源唤醒待同步", details: parts[1])
                } else {
                    self.restoreCallerWindow(fromManager: fromSettings)
                }
            }
            if !fromSettings && self.popover.isShown { self.panelModel.open(returnPage) }
        }
    }

    @objc func wakeNowCodex() {
        previewWakeAction(time: nil, service: .codex)
    }

    @objc func wakeNowAntigravity() {
        previewWakeAction(time: nil, service: .antigravity)
    }

    func previewWakeAction(time: String?, service: PanelService? = nil) {
        guard !readingDetails, !waking else { return }
        let fromSettings = accountManagerWindow?.isVisible == true && !popover.isShown
        let isAntigravity = (service ?? selectedService) == .antigravity
        readingDetails = true
        render()
        syncAccountManagerModel()
        backend(isAntigravity ? "agy-wake-preview" : "wake-preview", arguments: time.map { ["--time", $0] } ?? []) { code, output in
            self.readingDetails = false
            self.render()
            self.syncAccountManagerModel()
            self.popover.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            guard code == 0, let data = output.data(using: .utf8),
                  let preview = try? JSONDecoder().decode(WakeActionPreview.self, from: data) else {
                self.executionAlert(title: "暂时无法检查唤醒条件", details: output).runModal()
                self.restoreCallerWindow(fromManager: fromSettings)
                return
            }
            let alert = self.wakePreviewAlert(preview)
            if alert.runModal() == .alertSecondButtonReturn && preview.canRun && preview.showAction {
                self.executeWakeAction(preview, isAntigravity: isAntigravity, fromSettings: fromSettings)
            } else { self.restoreCallerWindow(fromManager: fromSettings) }
        }
    }

    func executeWakeAction(_ preview: WakeActionPreview, isAntigravity: Bool = false, fromSettings: Bool = false) {
        guard !waking else { return }
        waking = true
        render()
        syncAccountManagerModel()
        restoreCallerWindow(fromManager: fromSettings)
        let arguments = ["--token", preview.token] + (preview.time.map { ["--time", $0] } ?? [])
        backend(isAntigravity ? "agy-wake-execute" : "wake-execute", arguments: arguments,
                timeout: preview.executionTimeout) { code, output in
            self.waking = false
            self.render()
            self.syncAccountManagerModel()
            self.refresh()
            if isAntigravity {
                self.refreshAntigravityQuota(cachedOnly: true)
            } else {
                self.refreshQuota()
            }
            self.popover.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            let result = code == 0 ? output.data(using: .utf8).flatMap { try? JSONDecoder().decode(WakeActionResult.self, from: $0) } : nil
            self.executionAlert(title: result?.title ?? "唤醒操作未完成", details: result?.details ?? output).runModal()
            self.restoreCallerWindow(fromManager: fromSettings)
        }
    }

}
