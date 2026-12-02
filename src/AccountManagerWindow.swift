import AppKit
import SwiftUI

final class AccountManagerModel: ObservableObject {
    enum FilterTab: String, CaseIterable, Identifiable {
        case all = "全部"
        case chatgpt = "ChatGPT"
        case antigravity = "Antigravity"
        case api = "自定义 API"

        var id: String { rawValue }
    }

    struct ChatGPTItem: Identifiable, Equatable {
        let id: String
        let email: String
        let displayName: String?
        let effectiveTitle: String
        let plan: String
        let isCurrent: Bool
        let wakeEnabled: Bool
        let quotaSummary: String
        let canRemove: Bool
        let removeDisabledReason: String?
    }

    struct APIItem: Identifiable, Equatable {
        enum HealthState: Equatable {
            case ok, failed, checking, idle
        }

        let id: String
        let title: String
        let url: String
        let isCurrent: Bool
        let healthLabel: String
        let healthState: HealthState
        let canRemove: Bool
        let removeDisabledReason: String?
    }

    struct AntigravityItem: Identifiable, Equatable {
        let id: String
        let email: String?
        let effectiveTitle: String
        let isCurrent: Bool
        let wakeEnabled: Bool
        let quotaSummary: String
        let canRemove: Bool
        let removeDisabledReason: String?
    }

    @Published var selectedTab: FilterTab = .all
    @Published var chatgptItems: [ChatGPTItem] = []
    @Published var antigravityItems: [AntigravityItem] = []
    @Published var apiItems: [APIItem] = []
    @Published var monitoredRouteID = ""
    @Published var monitoredRouteAutomaticChecks = false
    @Published var monitoredProbeModel = ""
    @Published var monitoredProbeEffort = ""
    @Published var monitoredProbeModelOptions: [APIProbeModelOption] = []
    @Published var agyAvailable = false
    @Published var antigravityStoreEnabled = false
    @Published var canAddAntigravity = false
    @Published var antigravityQuotaSummary = "尚无额度数据"
    @Published var antigravityWakeEnabled = false
    @Published var antigravityProviderRestricted = false
    @Published var canOpenAntigravityDesktop = false
    @Published var isBusy = false
    @Published var statusBanner: String?

    var onAddChatGPT: (() -> Void)?
    var onSwitchChatGPT: ((String) -> Void)?
    var onToggleChatGPTWake: ((String, Bool) -> Void)?
    var onRenameChatGPT: ((String) -> Void)?
    var onRemoveChatGPT: ((String) -> Void)?

    var onAddAntigravity: (() -> Void)?
    var onEnrollCurrentAntigravity: (() -> Void)?
    var onSwitchAntigravity: ((String) -> Void)?
    var onRenameAntigravity: ((String) -> Void)?
    var onRemoveAntigravity: ((String) -> Void)?
    var onToggleAntigravityWake: ((Bool) -> Void)?
    var onRecoverAntigravity: (() -> Void)?
    var onOpenAntigravityDesktop: (() -> Void)?
    var onContinueAntigravityCLI: (() -> Void)?

    var onAddAPI: (() -> Void)?
    var onSwitchAPI: ((String) -> Void)?
    var onRenameAPI: ((String) -> Void)?
    var onReapplyAPI: ((String) -> Void)?
    var onRemoveAPI: ((String) -> Void)?
    var onSelectMonitoredRoute: ((String) -> Void)?
    var onSetMonitoredRouteAutomaticChecks: ((Bool) -> Void)?
    var onSetMonitoredProbeConfig: ((String, String) -> Void)?
    var onPromptCustomProbeModel: (() -> Void)?

    var onOpenMainPanel: (() -> Void)?
}

struct AccountManagerView: View {
    @ObservedObject var model: AccountManagerModel
    @State private var copiedAPIID: String?

    private var showsChatGPT: Bool {
        model.selectedTab == .all || model.selectedTab == .chatgpt
    }

    private var showsAntigravity: Bool {
        model.agyAvailable && (model.selectedTab == .all || model.selectedTab == .antigravity)
    }

    private var showsAPI: Bool {
        model.selectedTab == .all || model.selectedTab == .api
    }

    private var availableTabs: [AccountManagerModel.FilterTab] {
        if model.agyAvailable { return AccountManagerModel.FilterTab.allCases }
        return [.all, .chatgpt, .api]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker("分类", selection: $model.selectedTab) {
                    ForEach(availableTabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)

                Spacer()

                Menu {
                    Button("ChatGPT 订阅账号…") { model.onAddChatGPT?() }
                    if model.antigravityStoreEnabled {
                        Button("Google Antigravity 账号…") { model.onAddAntigravity?() }
                            .disabled(!model.canAddAntigravity)
                    }
                    Divider()
                    Button("Codex 自定义 API…") { model.onAddAPI?() }
                } label: {
                    Label("添加账号", systemImage: "plus")
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .disabled(model.isBusy)
            }

            if let banner = model.statusBanner, !banner.isEmpty {
                HStack(spacing: 8) {
                    if model.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                    Text(banner)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if showsChatGPT {
                        chatGPTSection
                    }
                    if showsAntigravity {
                        antigravitySection
                    }
                    if showsAPI {
                        apiSection
                    }
                }
                .padding(.vertical, 2)
            }

            Divider()

            HStack {
                Text(summaryFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("在菜单栏打开主面板") {
                    model.onOpenMainPanel?()
                }
                .controlSize(.small)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 460)
    }

    private var summaryFooter: String {
        var parts = ["\(model.chatgptItems.count) 个 ChatGPT", "\(model.apiItems.count) 个自定义 API"]
        if model.agyAvailable {
            if model.antigravityItems.isEmpty {
                parts.append("Antigravity 当前 CLI 只读监控")
            } else {
                parts.append("\(model.antigravityItems.count) 个 Antigravity")
            }
        }
        return "共 " + parts.joined(separator: " · ") + "（增删改后实时同步到主界面）"
    }

    private var chatGPTSection: some View {
        sectionContainer(
            title: "ChatGPT 订阅账号",
            count: model.chatgptItems.count,
            addTitle: "添加 ChatGPT…",
            onAdd: { model.onAddChatGPT?() }
        ) {
            Text("仅用于切换本人合法持有的个人/工作账号（最多 8 个），请勿用于多人共享或批量轮换。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.chatgptItems.isEmpty {
                emptyRow("尚未添加 ChatGPT 订阅账号，点击右上角可完成 OAuth 登录并同步到主界面。")
            } else {
                ForEach(model.chatgptItems) { item in
                    accountCard(
                        icon: "person.crop.circle",
                        title: item.effectiveTitle,
                        badge: item.plan.isEmpty ? nil : item.plan,
                        isCurrent: item.isCurrent,
                        subtitle: item.email + " · " + item.quotaSummary,
                        wakeEnabled: item.wakeEnabled,
                        onToggleWake: { enabled in model.onToggleChatGPTWake?(item.id, enabled) },
                        onSwitch: item.isCurrent ? nil : { model.onSwitchChatGPT?(item.id) },
                        onRename: { model.onRenameChatGPT?(item.id) },
                        canRemove: item.canRemove,
                        removeHelp: item.removeDisabledReason ?? "移除此 ChatGPT 账号",
                        onRemove: { model.onRemoveChatGPT?(item.id) }
                    )
                }
            }
        }
    }

    private var antigravitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                let heading = model.antigravityItems.isEmpty
                    ? "Google Antigravity（当前 CLI 会话）"
                    : "Google Antigravity（\(model.antigravityItems.count)）"
                Text(heading)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.antigravityStoreEnabled {
                    Button("收录当前登录") { model.onEnrollCurrentAntigravity?() }
                        .controlSize(.small)
                        .disabled(model.isBusy || !model.canAddAntigravity && model.antigravityItems.isEmpty)
                    Button("添加账号…") { model.onAddAntigravity?() }
                        .controlSize(.small)
                        .disabled(model.isBusy || !model.canAddAntigravity)
                }
                if model.canOpenAntigravityDesktop {
                    Button("打开桌面端") { model.onOpenAntigravityDesktop?() }
                        .controlSize(.small)
                        .disabled(model.isBusy)
                }
                Button("续接 CLI (agy -c)") { model.onContinueAntigravityCLI?() }
                    .controlSize(.small)
                    .disabled(model.isBusy)
            }

            Text("支持收录最多 \(AntigravityAccountStore.maxProfiles) 个本人个人/工作账号；永远仅查询当前已登录账号额度，不后台轮换。")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                if model.antigravityItems.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("当前 Antigravity CLI")
                                    .font(.headline)
                                    .lineLimit(1)
                                if model.antigravityProviderRestricted {
                                    Text("自动请求已暂停")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                                }
                                activeBadge
                            }
                            Text(model.antigravityQuotaSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        HStack(spacing: 4) {
                            Text("唤醒")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Toggle(
                                "自动唤醒",
                                isOn: Binding(
                                    get: { model.antigravityWakeEnabled },
                                    set: { newValue in model.onToggleAntigravityWake?(newValue) }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(model.isBusy)
                        }
                        .help("开启或关闭当前 Antigravity CLI 会话的每日定时自动唤醒")
                    }
                    .padding(12)
                    .background(cardBackground(isCurrent: true))
                } else {
                    ForEach(model.antigravityItems) { item in
                        let subtitle = [item.email, item.quotaSummary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                        accountCard(
                            icon: "sparkles",
                            title: item.effectiveTitle,
                            badge: item.isCurrent && model.antigravityProviderRestricted ? "自动请求已暂停" : nil,
                            isCurrent: item.isCurrent,
                            subtitle: subtitle,
                            wakeEnabled: item.isCurrent ? item.wakeEnabled : nil,
                            onToggleWake: item.isCurrent ? { enabled in model.onToggleAntigravityWake?(enabled) } : nil,
                            onSwitch: item.isCurrent ? nil : { model.onSwitchAntigravity?(item.id) },
                            onRename: { model.onRenameAntigravity?(item.id) },
                            canRemove: item.canRemove,
                            removeHelp: item.removeDisabledReason ?? "移除此 Antigravity 账号",
                            onRemove: { model.onRemoveAntigravity?(item.id) }
                        )
                    }
                }

                if model.antigravityProviderRestricted {
                    HStack {
                        Text("服务商已限制当前账号，自动请求已暂停")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("手动恢复检查") { model.onRecoverAntigravity?() }
                            .disabled(model.isBusy)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var apiSection: some View {
        sectionContainer(
            title: "Codex 自定义 API",
            count: model.apiItems.count,
            addTitle: "添加 API…",
            onAdd: { model.onAddAPI?() }
        ) {
            if model.apiItems.isEmpty {
                emptyRow("尚未添加自定义 API 连接，支持 OpenAI Responses API 兼容端点。")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("监控连接", selection: Binding(
                        get: { model.monitoredRouteID }, set: { model.onSelectMonitoredRoute?($0) }
                    )) {
                        Text("不监控").tag("")
                        ForEach(model.apiItems) { Text($0.title).tag($0.id) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("account-manager-monitored-route")
                    if !model.monitoredRouteID.isEmpty {
                        Toggle("自动健康检测（每 5 分钟）", isOn: Binding(
                            get: { model.monitoredRouteAutomaticChecks },
                            set: { model.onSetMonitoredRouteAutomaticChecks?($0) }
                        ))
                        .help("使用选定的检测模型（未指定时跟随默认模型）发送最小生成请求，可能消耗额度。")
                        .accessibilityIdentifier("account-manager-monitor-auto-checks")
                        probeConfigControls
                    }
                }
                .disabled(model.isBusy)
                ForEach(model.apiItems) { item in
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.title3)
                            .foregroundStyle(item.isCurrent ? Color.accentColor : Color.secondary)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.headline)
                                    .lineLimit(1)
                                if item.isCurrent {
                                    activeBadge
                                }
                                healthPill(label: item.healthLabel, state: item.healthState)
                            }
                            Text(item.url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }

                        Spacer()

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.url, forType: .string)
                            copiedAPIID = item.id
                        } label: {
                            Image(systemName: copiedAPIID == item.id ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("复制 API 地址")

                        if !item.isCurrent {
                            Button("切换") {
                                model.onSwitchAPI?(item.id)
                            }
                            .controlSize(.small)
                            .disabled(model.isBusy)
                        } else {
                            Button("重新应用") {
                                model.onReapplyAPI?(item.id)
                            }
                            .controlSize(.small)
                            .disabled(model.isBusy)
                            .help("重新写入 Codex 配置并同步本地 CC Switch 模型目录")
                        }

                        Button {
                            model.onRenameAPI?(item.id)
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.isBusy)
                        .help("编辑显示名称与详情")

                        Button(role: .destructive) {
                            model.onRemoveAPI?(item.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!item.canRemove || model.isBusy)
                        .help(item.removeDisabledReason ?? "移除此 API 连接")
                    }
                    .padding(12)
                    .background(cardBackground(isCurrent: item.isCurrent))
                }
            }
        }
    }

    @ViewBuilder
    private var probeConfigControls: some View {
        let modelIDs = model.monitoredProbeModelOptions.map(\.id)
        let extraModel = (!model.monitoredProbeModel.isEmpty && !modelIDs.contains(model.monitoredProbeModel))
            ? model.monitoredProbeModel : nil
        let selectedLevels = model.monitoredProbeModelOptions.first { $0.id == model.monitoredProbeModel }?.reasoningLevels ?? []
        let baseEfforts = selectedLevels.isEmpty ? ["none", "minimal", "low", "medium", "high"] : selectedLevels
        let effortOptions = (!model.monitoredProbeEffort.isEmpty && !baseEfforts.contains(model.monitoredProbeEffort))
            ? baseEfforts + [model.monitoredProbeEffort] : baseEfforts

        HStack(spacing: 8) {
            Picker("检测模型", selection: Binding(
                get: { model.monitoredProbeModel },
                set: { newModel in
                    let levels = model.monitoredProbeModelOptions.first { $0.id == newModel }?.reasoningLevels ?? []
                    let nextEffort = (levels.isEmpty || model.monitoredProbeEffort.isEmpty || levels.contains(model.monitoredProbeEffort))
                        ? model.monitoredProbeEffort : ""
                    model.onSetMonitoredProbeConfig?(newModel, nextEffort)
                }
            )) {
                Text("跟随默认模型").tag("")
                ForEach(model.monitoredProbeModelOptions) { option in
                    Text(option.id).tag(option.id)
                }
                if let extraModel {
                    Text(extraModel).tag(extraModel)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("account-manager-probe-model")

            Button("自定义…") {
                model.onPromptCustomProbeModel?()
            }
            .controlSize(.small)
            .help("手动输入用于该连接健康检测的模型名称")

            Picker("推理档位", selection: Binding(
                get: { model.monitoredProbeEffort },
                set: { newEffort in
                    model.onSetMonitoredProbeConfig?(model.monitoredProbeModel, newEffort)
                }
            )) {
                Text("自动最低").tag("")
                ForEach(effortOptions, id: \.self) { effort in
                    Text(effort).tag(effort)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 165)
            .accessibilityIdentifier("account-manager-probe-effort")
        }
    }

    @ViewBuilder
    private func sectionContainer<Content: View>(
        title: String,
        count: Int,
        addTitle: String,
        onAdd: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(title)（\(count)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(addTitle, action: onAdd)
                    .controlSize(.small)
                    .disabled(model.isBusy)
            }
            content()
        }
    }

    @ViewBuilder
    private func accountCard(
        icon: String,
        title: String,
        badge: String?,
        isCurrent: Bool,
        subtitle: String,
        wakeEnabled: Bool?,
        onToggleWake: ((Bool) -> Void)?,
        onSwitch: (() -> Void)?,
        onRename: @escaping () -> Void,
        canRemove: Bool,
        removeHelp: String,
        onRemove: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    if let badge {
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    if isCurrent {
                        activeBadge
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let wakeEnabled, let onToggleWake {
                HStack(spacing: 4) {
                    Text("唤醒")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(
                        "自动唤醒",
                        isOn: Binding(
                            get: { wakeEnabled },
                            set: { newValue in onToggleWake(newValue) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isBusy)
                }
                .help("开启或关闭每日定时自动唤醒")
            }

            if let onSwitch {
                Button("切换", action: onSwitch)
                    .controlSize(.small)
                    .disabled(model.isBusy)
            }

            Button(action: onRename) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .disabled(model.isBusy)
            .help("修改显示名称")

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!canRemove || model.isBusy)
            .help(removeHelp)
        }
        .padding(12)
        .background(cardBackground(isCurrent: isCurrent))
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
            )
    }

    private var activeBadge: some View {
        Text("当前使用")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
    }

    private func healthPill(label: String, state: AccountManagerModel.APIItem.HealthState) -> some View {
        let color: Color = {
            switch state {
            case .ok: return .green
            case .failed: return .red
            case .checking: return .orange
            case .idle: return .secondary
            }
        }()
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.secondary.opacity(0.10)))
    }

    private func cardBackground(isCurrent: Bool) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isCurrent ? Color.accentColor.opacity(0.06) : Color.secondary.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isCurrent ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.18), lineWidth: 1)
            )
    }
}
