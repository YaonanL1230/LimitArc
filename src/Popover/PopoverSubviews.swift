import SwiftUI

struct PopoverSubviews: View {
    @ObservedObject var model: PopoverViewModel

    private var data: PopoverData { model.data }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.selection.page {
            case .wakeSettings: wakeSettings
            case .wakeRecords: records
            case .resetCards(let account):
                if let details = model.resetDetails(account) { details }
                else { note("暂无重置卡数据") }
            case .apiHealth(let name):
                if let connection = data.apiConnections.first(where: { $0.name == name }),
                   let health = data.health(for: connection) {
                    APIHealthDetails(title: connection.title, snapshot: health) { model.onAction(.refreshAPIHistory) }
                } else {
                    note("暂无连接数据")
                }
            case .main: EmptyView()
            }
        }
        .padding(.vertical, PopoverLayout.sectionSpacing)
        .padding(.horizontal, PopoverLayout.margin)
    }

    private var wakeSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            section("每日唤醒时段")
            PopoverMenuRow(data.savingSchedule ? "保存中…" : "编辑唤醒时间…", trailing: data.wakeZoneLabel,
                           busy: data.savingSchedule, identifier: "popover-edit-schedule") {
                model.onAction(.editSchedule)
            }
            .disabled(!data.canEditSchedule)
            .help([data.wakeZoneLabel, data.snapshot.target].filter { !$0.isEmpty }.joined(separator: "\n"))
            if data.wakeTimes.isEmpty { note("尚未配置时段，自动唤醒已停用。") }
            if !data.snapshot.powerMessage.isEmpty { note(data.snapshot.powerMessage) }

            section("Codex").padding(.top, 6)
            periods(for: .codex)
            ForEach(data.codexCards, id: \.name) { account in
                wakeToggle(data.codexTitle(account), isOn: account.active == true, busy: data.updatingCodexWake == account.name,
                           help: [account.email, data.codexWakeFeedback[account.name]].compactMap { $0 }.joined(separator: "\n"),
                           identifier: "codex-wake-\(account.name)") { enabled in
                    model.onAction(.toggleCodexWake(account.name, enabled))
                }
                .disabled(data.updatingCodexWake != nil)
            }
            codexWakeModelControls

            if data.antigravityAvailable {
                section("Antigravity").padding(.top, 6)
                periods(for: .antigravity)
                let currentID = AntigravityQuotaSnapshot.currentAccountID
                let isOn = AntigravityPool.allCases.contains { data.wakeModel($0) != nil }
                let activeTitle = data.activeAntigravityProfile?.effectiveTitle
                let toggleLabel = activeTitle.map { "当前登录账号（\($0)）" } ?? "当前 CLI"
                wakeToggle(toggleLabel, isOn: isOn, busy: data.updatingAntigravityWake == currentID,
                           help: data.antigravityWakeFeedback ?? "开启或关闭当前已登录 Antigravity 账号的每日定时自动唤醒",
                           identifier: "agy-wake-current") { enabled in
                    model.onAction(.toggleAntigravityWake(enabled))
                }
                .disabled(!canChangeAntigravityWake)
                if data.antigravityProfiles.count > 1 {
                    note("定时唤醒仅对当前已登录账号生效，不会后台自动切号。")
                }
                if isOn {
                    ForEach(AntigravityPool.allCases, id: \.self) { pool in
                        let savedModel = data.wakeModel(pool)
                        let key = "\(currentID):\(pool.wakeKey)"
                        wakeToggle(pool.title, role: "定时唤醒", isOn: savedModel != nil, busy: data.updatingAntigravityWake == key,
                                   help: savedModel ?? "为此模型池启用定时唤醒", identifier: "agy-wake-pool-\(key)") { enabled in
                            model.onAction(.togglePoolWake(pool, enabled))
                        }
                        .padding(.leading, 16)
                        .disabled(!canChangeAntigravityWake)
                        if savedModel != nil {
                            antigravityPoolModelControl(pool, currentID: currentID)
                                .padding(.leading, 28)
                        }
                    }
                    PopoverMenuRow(data.refreshingAntigravityWakeModels ? "刷新模型中…" : "刷新 Antigravity 模型列表",
                                   trailing: data.snapshot.agyWake?.modelsUpdatedAt != nil ? "已缓存" : nil,
                                   busy: data.refreshingAntigravityWakeModels,
                                   identifier: "agy-wake-refresh-models") {
                        model.onAction(.refreshAntigravityWakeModels)
                    }
                    .padding(.leading, 16)
                    .disabled(data.refreshingAntigravityWakeModels || !canChangeAntigravityWake)
                }
            }

            PopoverMenuRow("在设置窗口中管理唤醒与模型…", arrow: true, identifier: "popover-open-wake-settings") {
                model.onAction(.openSettings(.wake))
            }
            .padding(.top, 8)
        }
    }

    private var canChangeAntigravityWake: Bool {
        data.updatingAntigravityWake == nil && data.antigravityActionStatus == nil
    }

    private var codexWakeModelControls: some View {
        VStack(spacing: 4) {
            wakeModelMenu("唤醒模型", value: data.codexWakeModelLabel, busy: data.updatingCodexWakeModel,
                          help: "默认自动选择最轻量的可见模型，也可以按需固定指定模型", identifier: "codex-wake-model") {
                WakeModelMenuContent.codexModelItems(
                    recommended: data.snapshot.recommendedCodexWakeModel ?? data.snapshot.effectiveCodexWakeModel,
                    options: data.codexWakeModelOptions
                ) { model.onAction(.setCodexWakeModel($0, data.snapshot.codexWakeReasoningEffort)) }
            }
            .disabled(data.updatingCodexWakeModel)

            wakeModelMenu("推理强度", value: data.codexWakeEffortLabel, busy: data.updatingCodexWakeModel,
                          help: "默认使用最低推理强度以加快定时唤醒并减少消耗", identifier: "codex-wake-effort") {
                WakeModelMenuContent.codexEffortItems(efforts: data.codexWakeAvailableEfforts) {
                    model.onAction(.setCodexWakeModel(data.snapshot.codexWakeModel, $0))
                }
            }
            .disabled(data.updatingCodexWakeModel)
        }
    }

    private func antigravityPoolModelControl(_ pool: AntigravityPool, currentID: String) -> some View {
        let busy = data.updatingAntigravityWake == "\(currentID):\(pool.wakeKey):model" || data.refreshingAntigravityWakeModels
        return wakeModelMenu("唤醒模型", value: data.antigravityWakeModelLabel(for: pool), busy: busy,
                             help: "默认使用该模型池最轻量模型，也可指定特定模型", identifier: "agy-wake-model-\(pool.wakeKey)") {
            WakeModelMenuContent.antigravityPoolItems(
                recommended: data.recommendedAntigravityWakeModel(for: pool),
                options: data.antigravityWakeModelOptions(for: pool),
                select: { model.onAction(.setAntigravityWakeModel(pool, $0)) },
                refresh: { model.onAction(.refreshAntigravityWakeModels) }
            )
        }
        .disabled(busy || !canChangeAntigravityWake)
    }

    private func wakeModelMenu<Content: View>(_ title: String, value: String, busy: Bool, help: String,
                                            identifier: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Menu {
                content()
            } label: {
                Text(busy ? "保存中…" : value)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier(identifier)
        }
        .frame(minHeight: 24)
        .help(help)
    }

    private func periods(for service: PanelService) -> some View {
        VStack(spacing: 4) {
            ForEach(data.wakeTimes, id: \.self) { time in
                let period = data.period(time, for: service)
                PopoverMenuRow(time, trailing: period.text, arrow: true, identifier: "\(service)-wake-period-\(time)") {
                    model.onAction(.wakePeriod(service, time))
                }
                .help(period.details ?? period.text)
                .disabled(!data.canReadRecords)
            }
        }
    }

    private func wakeToggle(_ title: String, role: String = "自动唤醒", isOn: Bool, busy: Bool, help: String, identifier: String,
                            action: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: action)) {
            HStack {
                Text(title).font(.system(size: 12)).lineLimit(1)
                Spacer(minLength: 0)
                Text(busy ? "保存中…" : role).font(.system(size: 10)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .frame(minHeight: 28)
        .help(help)
        .accessibilityLabel("\(title) \(role)")
        .accessibilityIdentifier(identifier)
    }

    private var records: some View {
        VStack(spacing: 6) {
            PopoverMenuRow("Codex 唤醒记录") { model.onAction(.wakeRecords(.codex)) }
            if data.antigravityAvailable {
                PopoverMenuRow("Antigravity 唤醒记录") { model.onAction(.wakeRecords(.antigravity)) }
            }
        }
        .disabled(!data.canReadRecords)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ message: String) -> some View {
        Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }
}
