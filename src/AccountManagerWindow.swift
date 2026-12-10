import AppKit
import SwiftUI

final class AccountManagerModel: ObservableObject {
    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "general"
        case accounts = "accounts"
        case desktopCard = "desktopCard"
        case wake = "wake"
        case notifications = "notifications"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return "通用与外观"
            case .accounts: return "账号与连接"
            case .desktopCard: return "桌面卡片"
            case .wake: return "定时唤醒"
            case .notifications: return "通知与诊断"
            }
        }

        var subtitle: String {
            switch self {
            case .general: return "登录启动、面板外观配色与后台轮询"
            case .accounts: return "管理 ChatGPT、Antigravity 与自定义 API 连接"
            case .desktopCard: return "悬浮球形态、卡片尺寸、显示池与不透明度"
            case .wake: return "共享唤醒时段、自动唤醒开关与模型配置"
            case .notifications: return "系统通知提醒、执行诊断与本地用量统计"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .accounts: return "person.2"
            case .desktopCard: return "macwindow.on.rectangle"
            case .wake: return "alarm"
            case .notifications: return "bell.badge"
            }
        }
    }

    enum FilterTab: String, CaseIterable, Identifiable {
        case all = "全部"
        case chatgpt = "ChatGPT"
        case antigravity = "Antigravity"
        case api = "自定义 API"

        var id: String { rawValue }
    }

    enum MoveDirection: Int, CaseIterable {
        case up = -1
        case down = 1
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

    struct WakePeriodItem: Identifiable, Equatable {
        let id: String
        let time: String
        let state: String
        let text: String
        let details: String?
    }

    struct AntigravityPoolWakeItem: Identifiable, Equatable {
        let pool: AntigravityPool
        var id: String { pool.wakeKey }
        let title: String
        let enabled: Bool
        let configuredModel: String?
        let effectiveModelLabel: String
        let recommendedModel: String
        let options: [AntigravityWakeModelOption]
        let isBusy: Bool
    }

    // Navigation
    @Published var selectedSection: SettingsSection = .general
    @Published var selectedTab: FilterTab = .all

    // General & Appearance
    @Published var launchAtLogin = false
    @Published var updatingLogin = false
    @Published var panelAppearance: PopoverAppearanceMode = .system
    @Published var panelPalette: PopoverPalette = .ocean
    @Published var antigravityAutoPoll = false

    // Accounts & Connections
    @Published var chatgptItems: [ChatGPTItem] = []
    @Published var canAddChatGPT = true
    @Published var antigravityItems: [AntigravityItem] = []
    @Published var apiItems: [APIItem] = []
    @Published var monitoredRouteID = ""
    @Published var monitoredRouteTitle = ""
    @Published var monitoredRouteAutomaticChecks = false
    @Published var canCheckMonitoredRouteNow = false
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

    // Desktop Card & Orb
    @Published var desktopCardHidden = false
    @Published var desktopCardMode: DesktopCardMode = .floatingOrb
    @Published var desktopCardSize: DesktopCardSize = .medium
    @Published var desktopCardOpacity: Double = 0.85
    @Published var desktopCardRestoreOpacityOnHover = true
    @Published var desktopCardLocked = false
    @Published var desktopOrbTriggerMode: DesktopOrbTriggerMode = .click
    @Published var desktopOrbDisplayTarget: DesktopOrbDisplayTarget = .auto
    @Published var desktopAntigravityPool: DesktopAntigravityPool = .gemini

    // Wake Schedule
    @Published var wakeTimes: [String] = []
    @Published var disabledWakeTimes: Set<String> = []
    @Published var wakeZoneLabel = "时区待确认"
    @Published var wakeTargetSummary = ""
    @Published var powerMessage = ""
    @Published var savingSchedule = false
    @Published var canEditSchedule = false
    @Published var waking = false
    @Published var readingDetails = false
    @Published var codexWakePeriods: [WakePeriodItem] = []
    @Published var antigravityWakePeriods: [WakePeriodItem] = []
    @Published var codexWakeModel: String? = nil
    @Published var codexWakeEffort: String? = nil
    @Published var codexWakeModelLabel = "自动最轻"
    @Published var codexWakeEffortLabel = "最低 (low)"
    @Published var recommendedCodexWakeModel: String? = nil
    @Published var codexWakeModelOptions: [WakeModelOption] = []
    @Published var codexWakeAvailableEfforts: [String] = ["low", "medium", "high"]
    @Published var updatingCodexWakeModel = false
    @Published var updatingCodexWakeAccount: String? = nil
    @Published var canRunManualCodexWake = false
    @Published var canRunManualAntigravityWake = false
    @Published var antigravityPoolWakeItems: [AntigravityPoolWakeItem] = []
    @Published var antigravityWakeModelsCached = false
    @Published var refreshingAntigravityWakeModels = false
    @Published var updatingAntigravityWake = false
    @Published var activeAntigravityTitle: String? = nil

    // Notifications
    @Published var notificationsEnabled = true
    @Published var notifyLowQuota = true
    @Published var notifyResetRecovery = true
    @Published var notifyWakeFailures = true
    @Published var notifyEmeraldOutage = true

    // Status
    @Published var isBusy = false
    @Published var statusBanner: String?

    // General callbacks
    var onSetLaunchAtLogin: ((Bool) -> Void)?
    var onSetPanelAppearance: ((PopoverAppearanceMode) -> Void)?
    var onSetPanelPalette: ((PopoverPalette) -> Void)?
    var onSetAntigravityAutoPoll: ((Bool) -> Void)?

    // Accounts callbacks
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
    var onCheckMonitoredRouteNow: (() -> Void)?
    var onOpenStatistics: (() -> Void)?

    // Desktop Card callbacks
    var onSetDesktopCardHidden: ((Bool) -> Void)?
    var onSetDesktopCardMode: ((DesktopCardMode) -> Void)?
    var onSetDesktopCardSize: ((DesktopCardSize) -> Void)?
    var onSetDesktopCardOpacity: ((Double) -> Void)?
    var onSetDesktopCardRestoreOpacityOnHover: ((Bool) -> Void)?
    var onSetDesktopCardLocked: ((Bool) -> Void)?
    var onSetDesktopOrbTriggerMode: ((DesktopOrbTriggerMode) -> Void)?
    var onSetDesktopOrbDisplayTarget: ((DesktopOrbDisplayTarget) -> Void)?
    var onSetDesktopAntigravityPool: ((DesktopAntigravityPool) -> Void)?
    var onRefreshDesktopCard: (() -> Void)?

    // Wake callbacks
    var onEditSchedule: (() -> Void)?
    var onInspectWakePeriod: ((PanelService, String) -> Void)?
    var onSetCodexWakeModel: ((String?, String?) -> Void)?
    var onToggleAntigravityPoolWake: ((AntigravityPool, Bool) -> Void)?
    var onSetAntigravityWakeModel: ((AntigravityPool, String?) -> Void)?
    var onRefreshAntigravityWakeModels: (() -> Void)?
    var onRunManualCodexWake: (() -> Void)?
    var onRunManualAntigravityWake: (() -> Void)?

    // Notifications & Diagnostics callbacks
    var onSetNotificationsEnabled: ((Bool) -> Void)?
    var onSetNotifyLowQuota: ((Bool) -> Void)?
    var onSetNotifyResetRecovery: ((Bool) -> Void)?
    var onSetNotifyWakeFailures: ((Bool) -> Void)?
    var onSetNotifyEmeraldOutage: ((Bool) -> Void)?
    var onShowCodexExecutionDetails: (() -> Void)?
    var onShowAntigravityExecutionDetails: (() -> Void)?
    var onShowCodexWakeRecords: (() -> Void)?
    var onShowAntigravityWakeRecords: (() -> Void)?
    var onShowLocalUsageStats: (() -> Void)?
    var onShowAbout: (() -> Void)?

    var onOpenMainPanel: (() -> Void)?
    var onMoveAccount: ((String, AccountDisplayGroup, MoveDirection) -> Void)?

    var totalAccountCount: Int {
        chatgptItems.count + antigravityItems.count + apiItems.count
    }

    func accountIDs(in group: AccountDisplayGroup) -> [String] {
        switch group {
        case .chatgpt: return chatgptItems.map(\.id)
        case .antigravity: return antigravityItems.map(\.id)
        case .api: return apiItems.map(\.id)
        }
    }

    func moveTarget(for id: String, in group: AccountDisplayGroup, direction: MoveDirection) -> String? {
        let ids = accountIDs(in: group)
        guard let index = ids.firstIndex(of: id) else { return nil }
        let target = index + direction.rawValue
        return ids.indices.contains(target) ? ids[target] : nil
    }
}

struct AccountManagerView: View {
    @ObservedObject var model: AccountManagerModel
    @State private var copiedAPIID: String?

    private static let opacityPresets = [100, 85, 70, 55, 40]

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

    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return version.map { "v\($0)" } ?? ""
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 184)
                .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                contentHeader
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                    .padding(.bottom, 12)

                Divider()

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
                    .padding(.horizontal, 22)
                    .padding(.top, 12)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch model.selectedSection {
                        case .general: generalSection
                        case .accounts: accountsSection
                        case .desktopCard: desktopCardSection
                        case .wake: wakeSection
                        case .notifications: notificationsSection
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 740, minHeight: 500)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let icon = AppBrand.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppBrand.name)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("偏好设置")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 14)

            VStack(spacing: 3) {
                ForEach(AccountManagerModel.SettingsSection.allCases) { section in
                    let selected = model.selectedSection == section
                    Button {
                        model.selectedSection = section
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: section.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 18)
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            Text(section.title)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.85))
                            Spacer(minLength: 4)
                            if section == .accounts, model.totalAccountCount > 0 {
                                Text("\(model.totalAccountCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings-sidebar-\(section.rawValue)")
                }
            }
            .padding(.horizontal, 8)

            Spacer()

            Divider()
                .padding(.horizontal, 12)

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    model.onOpenMainPanel?()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "menubar.arrow.up.rectangle")
                            .font(.system(size: 11.5))
                        Text("打开主面板")
                            .font(.system(size: 12))
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                if !appVersionText.isEmpty {
                    Text("\(AppBrand.name) \(appVersionText)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 8)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Content Header

    private var contentHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.selectedSection.title)
                    .font(.system(size: 17, weight: .semibold))
                Text(model.selectedSection.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            switch model.selectedSection {
            case .accounts:
                Menu {
                    Button(model.canAddChatGPT ? "ChatGPT 订阅账号…" : "重新授权 ChatGPT 订阅账号…") {
                        model.onAddChatGPT?()
                    }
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
                .accessibilityIdentifier("settings-add-account")
            case .desktopCard:
                Button {
                    model.onRefreshDesktopCard?()
                } label: {
                    Label("立即刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(model.isBusy)
            case .wake:
                Button(model.savingSchedule ? "保存中…" : "编辑唤醒时间…") {
                    model.onEditSchedule?()
                }
                .controlSize(.small)
                .disabled(!model.canEditSchedule)
                .accessibilityIdentifier("settings-edit-schedule")
            case .general, .notifications:
                EmptyView()
            }
        }
    }

    // MARK: - Section 1: General & Appearance

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup(title: "面板外观与配色") {
                settingsRow(title: "外观模式", subtitle: "控制菜单栏主面板的浅色与深色显示") {
                    Picker("外观模式", selection: Binding(
                        get: { model.panelAppearance },
                        set: { model.onSetPanelAppearance?($0) }
                    )) {
                        ForEach(PopoverAppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                    .accessibilityIdentifier("settings-panel-appearance")
                }

                rowDivider

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("配色方案")
                            .font(.system(size: 13))
                        Text("调整主面板的强调色与高亮风格")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        ForEach(PopoverPalette.allCases) { palette in
                            paletteOptionCard(palette)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            settingsGroup(title: "启动与后台刷新") {
                settingsRow(title: "登录时启动", subtitle: "随 macOS 系统登录自动启动 LimitArc") {
                    Toggle("登录时启动", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.onSetLaunchAtLogin?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.updatingLogin)
                    .accessibilityIdentifier("settings-launch-at-login")
                }

                rowDivider

                settingsRow(
                    title: "Antigravity 后台轮询（每 15 分钟）",
                    subtitle: "默认关闭（仅按 ⌘R 或点击刷新时查询）。开启后低频轮询当前已登录账号额度"
                ) {
                    Toggle("Antigravity 后台轮询", isOn: Binding(
                        get: { model.antigravityAutoPoll },
                        set: { model.onSetAntigravityAutoPoll?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("settings-agy-auto-poll")
                }
            }
        }
    }

    private func paletteOptionCard(_ palette: PopoverPalette) -> some View {
        let selected = model.panelPalette == palette
        let lightSwatch: Color = palette == .ocean
            ? Color(red: 0x16 / 255.0, green: 0x4B / 255.0, blue: 0x88 / 255.0)
            : Color(red: 0x39 / 255.0, green: 0x48 / 255.0, blue: 0x5D / 255.0)
        let darkSwatch: Color = palette == .ocean
            ? Color(red: 0x9C / 255.0, green: 0xC8 / 255.0, blue: 1.0)
            : Color(red: 0xBC / 255.0, green: 0xC9 / 255.0, blue: 0xD8 / 255.0)
        return Button {
            model.onSetPanelPalette?(palette)
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: -5) {
                    Circle().fill(lightSwatch).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(Color.white.opacity(0.6), lineWidth: 1))
                    Circle().fill(darkSwatch).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(Color.black.opacity(0.15), lineWidth: 1))
                }
                Text(palette.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 14))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(selected ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.18), lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-palette-\(palette.rawValue)")
    }

    // MARK: - Section 2: Accounts & Connections

    private var accountsSection: some View {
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

                Text(summaryFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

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
    }

    private var summaryFooter: String {
        var parts = ["\(model.chatgptItems.count) ChatGPT", "\(model.apiItems.count) API"]
        if model.agyAvailable, !model.antigravityItems.isEmpty {
            parts.append("\(model.antigravityItems.count) Antigravity")
        }
        return parts.joined(separator: " · ")
    }

    private var chatGPTSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ChatGPT 订阅账号（\(model.chatgptItems.count)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text("仅用于切换本人合法持有的个人/工作账号（最多 8 个），排序实时同步到主界面。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if model.chatgptItems.isEmpty {
                emptyRow("尚未添加 ChatGPT 订阅账号，点击右上角「添加账号」可完成 OAuth 登录。")
            } else {
                ForEach(model.chatgptItems) { item in
                    accountCard(
                        id: item.id,
                        group: .chatgpt,
                        icon: "person.crop.circle",
                        title: item.effectiveTitle,
                        badge: item.plan.isEmpty ? nil : item.plan,
                        isCurrent: item.isCurrent,
                        wakeEnabledBadge: item.wakeEnabled,
                        subtitle: item.email + " · " + item.quotaSummary,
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
                        .disabled(model.isBusy || (!model.canAddAntigravity && model.antigravityItems.isEmpty))
                }
                Menu {
                    if model.canOpenAntigravityDesktop {
                        Button("打开 Antigravity 桌面端") { model.onOpenAntigravityDesktop?() }
                    }
                    Button("续接终端会话 (agy -c)") { model.onContinueAntigravityCLI?() }
                    if model.antigravityStoreEnabled {
                        Divider()
                        Button("添加 Antigravity 账号…") { model.onAddAntigravity?() }
                            .disabled(!model.canAddAntigravity)
                    }
                } label: {
                    Label("工具", systemImage: "ellipsis.circle")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
                .disabled(model.isBusy)
            }

            Text("支持收录最多 \(AntigravityAccountStore.maxProfiles) 个本人账号；仅查询当前已登录账号额度，不后台轮换。")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                if !model.antigravityItems.contains(where: \.isCurrent) {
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
                                if model.antigravityWakeEnabled {
                                    wakePill
                                }
                            }
                            Text(model.antigravityQuotaSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()
                    }
                    .padding(12)
                    .background(cardBackground(isCurrent: true))
                }
                ForEach(model.antigravityItems) { item in
                    let subtitle = [item.email, item.quotaSummary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    accountCard(
                        id: item.id,
                        group: .antigravity,
                        icon: "sparkles",
                        title: item.effectiveTitle,
                        badge: item.isCurrent && model.antigravityProviderRestricted ? "自动请求已暂停" : nil,
                        isCurrent: item.isCurrent,
                        wakeEnabledBadge: item.isCurrent && item.wakeEnabled,
                        subtitle: subtitle,
                        onSwitch: item.isCurrent ? nil : { model.onSwitchAntigravity?(item.id) },
                        onRename: { model.onRenameAntigravity?(item.id) },
                        canRemove: item.canRemove,
                        removeHelp: item.removeDisabledReason ?? "移除此 Antigravity 账号",
                        onRemove: { model.onRemoveAntigravity?(item.id) }
                    )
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Codex 自定义 API（\(model.apiItems.count)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if model.apiItems.isEmpty {
                emptyRow("尚未添加自定义 API 连接，支持 OpenAI Responses API 兼容端点。")
            } else {
                // Dedicated monitoring configuration card visually separated from route cards
                settingsGroup(title: "连接健康监控") {
                    settingsRow(title: "监控连接", subtitle: "选定一个连接追踪断连率与响应健康度") {
                        Picker("监控连接", selection: Binding(
                            get: { model.monitoredRouteID }, set: { model.onSelectMonitoredRoute?($0) }
                        )) {
                            Text("不监控").tag("")
                            ForEach(model.apiItems) { Text($0.title).tag($0.id) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 200)
                        .accessibilityIdentifier("account-manager-monitored-route")
                    }

                    if !model.monitoredRouteID.isEmpty {
                        rowDivider

                        settingsRow(title: "自动健康检测（每 5 分钟）", subtitle: "发送最小生成请求探测连通性，可能产生极少量额度消耗") {
                            HStack(spacing: 8) {
                                Button("立即检测") { model.onCheckMonitoredRouteNow?() }
                                    .controlSize(.small)
                                    .disabled(!model.canCheckMonitoredRouteNow)
                                Button("断连统计") { model.onOpenStatistics?() }
                                    .controlSize(.small)
                                Toggle("自动健康检测（每 5 分钟）", isOn: Binding(
                                    get: { model.monitoredRouteAutomaticChecks },
                                    set: { model.onSetMonitoredRouteAutomaticChecks?($0) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .accessibilityIdentifier("account-manager-monitor-auto-checks")
                            }
                        }

                        rowDivider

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

                        moveControls(id: item.id, title: item.title, group: .api)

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

        VStack(alignment: .leading, spacing: 8) {
            settingsRow(title: "检测模型", subtitle: "未指定时跟随 CC Switch / Codex 默认模型") {
                HStack(spacing: 6) {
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
                    .labelsHidden()
                    .frame(maxWidth: 185)
                    .accessibilityIdentifier("account-manager-probe-model")

                    Button("自定义…") {
                        model.onPromptCustomProbeModel?()
                    }
                    .controlSize(.small)
                    .help("手动输入用于该连接健康检测的模型名称")
                }
            }

            rowDivider

            settingsRow(title: "推理档位", subtitle: "推荐使用自动最低以加快检测响应") {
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
                .labelsHidden()
                .frame(maxWidth: 150)
                .accessibilityIdentifier("account-manager-probe-effort")
            }
        }
    }

    // MARK: - Section 3: Desktop Card & Orb

    private var desktopCardSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup(title: "显示与形态") {
                settingsRow(title: "显示桌面卡片", subtitle: "在桌面悬浮球或常驻卡片中实时展示双服务额度") {
                    Toggle("显示桌面卡片", isOn: Binding(
                        get: { !model.desktopCardHidden },
                        set: { model.onSetDesktopCardHidden?(!$0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("settings-desktop-card-visible")
                }

                rowDivider

                settingsRow(title: "展示形态", subtitle: "悬浮球可展开查看详情，贴合桌面不遮挡应用窗口") {
                    Picker("展示形态", selection: Binding(
                        get: { model.desktopCardMode },
                        set: { model.onSetDesktopCardMode?($0) }
                    )) {
                        ForEach(DesktopCardMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    .accessibilityIdentifier("settings-desktop-card-mode")
                }
                .disabled(model.desktopCardHidden)
                .opacity(model.desktopCardHidden ? 0.55 : 1)

                rowDivider

                settingsRow(title: "卡片尺寸", subtitle: "中卡片同时展示多账号与双服务，小卡片仅展示主焦点") {
                    Picker("卡片尺寸", selection: Binding(
                        get: { model.desktopCardSize },
                        set: { model.onSetDesktopCardSize?($0) }
                    )) {
                        ForEach(DesktopCardSize.allCases, id: \.self) { size in
                            Text(size.title).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                    .accessibilityIdentifier("settings-desktop-card-size")
                }
                .disabled(model.desktopCardHidden)
                .opacity(model.desktopCardHidden ? 0.55 : 1)

                rowDivider

                settingsRow(title: "Antigravity 显示池", subtitle: "控制小卡片与悬浮球优先展示的模型配额池") {
                    Picker("Antigravity 显示池", selection: Binding(
                        get: { model.desktopAntigravityPool },
                        set: { model.onSetDesktopAntigravityPool?($0) }
                    )) {
                        ForEach(DesktopAntigravityPool.allCases, id: \.self) { pool in
                            Text(pool.title).tag(pool)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 230)
                    .accessibilityIdentifier("settings-desktop-agy-pool")
                }
                .disabled(model.desktopCardHidden)
                .opacity(model.desktopCardHidden ? 0.55 : 1)
            }

            if model.desktopCardMode == .floatingOrb {
                settingsGroup(title: "悬浮球交互") {
                    settingsRow(title: "展开方式", subtitle: "选择点击或悬停在悬浮球上时展开详细卡片") {
                        Picker("展开方式", selection: Binding(
                            get: { model.desktopOrbTriggerMode },
                            set: { model.onSetDesktopOrbTriggerMode?($0) }
                        )) {
                            ForEach(DesktopOrbTriggerMode.allCases, id: \.self) { trigger in
                                Text(trigger.title).tag(trigger)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 190)
                        .accessibilityIdentifier("settings-desktop-orb-trigger")
                    }

                    rowDivider

                    settingsRow(title: "球面显示", subtitle: "决定悬浮球表面显示双环或单一服务") {
                        Picker("球面显示", selection: Binding(
                            get: { model.desktopOrbDisplayTarget },
                            set: { model.onSetDesktopOrbDisplayTarget?($0) }
                        )) {
                            ForEach(DesktopOrbDisplayTarget.allCases, id: \.self) { target in
                                Text(target.title).tag(target)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 190)
                        .accessibilityIdentifier("settings-desktop-orb-target")
                    }
                }
                .disabled(model.desktopCardHidden)
                .opacity(model.desktopCardHidden ? 0.55 : 1)
            }

            settingsGroup(title: "透明度与位置") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("不透明度")
                                .font(.system(size: 13))
                            Text("拖动滑块实时预览桌面卡片透明效果")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(Int(round(model.desktopCardOpacity * 100)))%")
                            .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(
                                get: { model.desktopCardOpacity },
                                set: { model.onSetDesktopCardOpacity?($0) }
                            ),
                            in: 0.35...1.0,
                            step: 0.05
                        )
                        .accessibilityIdentifier("settings-desktop-card-opacity")

                        HStack(spacing: 4) {
                            ForEach(Self.opacityPresets, id: \.self) { preset in
                                let value = Double(preset) / 100.0
                                let active = abs(model.desktopCardOpacity - value) < 0.01
                                Button("\(preset)%") {
                                    model.onSetDesktopCardOpacity?(value)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(active ? .accentColor : nil)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                rowDivider

                settingsRow(title: "悬停时恢复 100%", subtitle: "鼠标移到桌面卡片或悬浮球上时自动恢复完全不透明") {
                    Toggle("悬停时恢复 100%", isOn: Binding(
                        get: { model.desktopCardRestoreOpacityOnHover },
                        set: { model.onSetDesktopCardRestoreOpacityOnHover?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("settings-desktop-restore-opacity")
                }

                rowDivider

                settingsRow(title: "锁定位置", subtitle: "防止拖拽桌面卡片或悬浮球时误移动") {
                    Toggle("锁定位置", isOn: Binding(
                        get: { model.desktopCardLocked },
                        set: { model.onSetDesktopCardLocked?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("settings-desktop-card-lock")
                }
            }
            .disabled(model.desktopCardHidden)
            .opacity(model.desktopCardHidden ? 0.55 : 1)
        }
    }

    // MARK: - Section 4: Wake Schedule

    private var wakeSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup(title: "每日共享唤醒时段") {
                settingsRow(
                    title: model.wakeTimes.isEmpty ? "尚未配置唤醒时段" : "当前时段（\(model.wakeZoneLabel)）",
                    subtitle: model.wakeTimes.isEmpty
                        ? "点击右上角「编辑唤醒时间…」添加每日定时时段"
                        : (model.wakeTargetSummary.isEmpty ? "Codex 与 Antigravity 共用此时段表" : model.wakeTargetSummary)
                ) {
                    if !model.wakeTimes.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(model.wakeTimes, id: \.self) { time in
                                let disabled = model.disabledWakeTimes.contains(time)
                                Text(disabled ? "\(time) 停用" : time)
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule().fill(disabled ? Color.secondary.opacity(0.10) : Color.accentColor.opacity(0.14))
                                    )
                                    .foregroundStyle(disabled ? Color.secondary : Color.accentColor)
                            }
                        }
                    }
                }

                if !model.powerMessage.isEmpty {
                    rowDivider
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.circle")
                            .foregroundStyle(.secondary)
                        Text(model.powerMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            settingsGroup(title: "Codex 定时唤醒") {
                if !model.codexWakePeriods.isEmpty {
                    VStack(spacing: 4) {
                        ForEach(model.codexWakePeriods) { period in
                            wakePeriodRow(period, service: .codex)
                        }
                    }
                    rowDivider
                }

                if model.chatgptItems.isEmpty {
                    Text("尚未添加 ChatGPT 订阅账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(model.chatgptItems) { item in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.effectiveTitle)
                                        .font(.system(size: 13))
                                    Text(item.email)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.updatingCodexWakeAccount == item.id {
                                    ProgressView().controlSize(.small)
                                }
                                Toggle("自动唤醒", isOn: Binding(
                                    get: { item.wakeEnabled },
                                    set: { model.onToggleChatGPTWake?(item.id, $0) }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .disabled(model.updatingCodexWakeAccount != nil || model.isBusy)
                                .accessibilityIdentifier("settings-codex-wake-\(item.id)")
                            }
                        }
                    }
                }

                rowDivider

                settingsRow(title: "唤醒模型", subtitle: "默认自动选择最轻量的可见模型以节省额度") {
                    let autoTitle = model.recommendedCodexWakeModel.map { "自动最轻（推荐 · \($0)）" } ?? "自动最轻（推荐）"
                    Menu {
                        Button(autoTitle) {
                            model.onSetCodexWakeModel?(nil, model.codexWakeEffort)
                        }
                        if !model.codexWakeModelOptions.isEmpty {
                            Divider()
                            ForEach(model.codexWakeModelOptions) { option in
                                Button(option.label) {
                                    model.onSetCodexWakeModel?(option.slug, model.codexWakeEffort)
                                }
                            }
                        }
                    } label: {
                        Text(model.updatingCodexWakeModel ? "保存中…" : model.codexWakeModelLabel)
                            .lineLimit(1)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(model.updatingCodexWakeModel)
                    .accessibilityIdentifier("settings-codex-wake-model")
                }

                rowDivider

                settingsRow(title: "推理强度", subtitle: "默认使用最低推理强度加快唤醒并降低消耗") {
                    let lowestEffort = model.codexWakeAvailableEfforts.first ?? "low"
                    Menu {
                        Button("最低（推荐 · \(lowestEffort)）") {
                            model.onSetCodexWakeModel?(model.codexWakeModel, nil)
                        }
                        Divider()
                        ForEach(model.codexWakeAvailableEfforts, id: \.self) { effort in
                            Button(effort) {
                                model.onSetCodexWakeModel?(model.codexWakeModel, effort)
                            }
                        }
                    } label: {
                        Text(model.updatingCodexWakeModel ? "保存中…" : model.codexWakeEffortLabel)
                            .lineLimit(1)
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(model.updatingCodexWakeModel)
                    .accessibilityIdentifier("settings-codex-wake-effort")
                }

                rowDivider

                HStack(spacing: 8) {
                    Button(model.waking ? "唤醒执行中…" : "手动运行 Codex 唤醒…") {
                        model.onRunManualCodexWake?()
                    }
                    .controlSize(.small)
                    .disabled(!model.canRunManualCodexWake)
                    .accessibilityIdentifier("settings-manual-codex-wake")

                    Button("最近执行详情…") {
                        model.onShowCodexExecutionDetails?()
                    }
                    .controlSize(.small)
                    .disabled(model.readingDetails || model.waking)

                    Spacer()
                    Text("手动运行不计入今日时段")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if model.agyAvailable {
                settingsGroup(title: "Antigravity 定时唤醒") {
                    if !model.antigravityWakePeriods.isEmpty {
                        VStack(spacing: 4) {
                            ForEach(model.antigravityWakePeriods) { period in
                                wakePeriodRow(period, service: .antigravity)
                            }
                        }
                        rowDivider
                    }

                    let toggleTitle = model.activeAntigravityTitle.map { "当前登录账号（\($0)）" } ?? "当前 Antigravity CLI"
                    settingsRow(
                        title: toggleTitle,
                        subtitle: model.antigravityItems.count > 1
                            ? "仅对当前已登录账号生效，不会后台自动切号"
                            : "开启或关闭当前已登录 Antigravity 账号的每日定时自动唤醒"
                    ) {
                        Toggle("Antigravity 自动唤醒", isOn: Binding(
                            get: { model.antigravityWakeEnabled },
                            set: { model.onToggleAntigravityWake?($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(model.updatingAntigravityWake || model.isBusy)
                        .accessibilityIdentifier("settings-agy-wake-toggle")
                    }

                    if model.antigravityWakeEnabled {
                        ForEach(model.antigravityPoolWakeItems) { poolItem in
                            rowDivider
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    Text(poolItem.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                    Spacer()
                                    if poolItem.enabled {
                                        Menu {
                                            Button("自动最轻（推荐 · \(poolItem.recommendedModel)）") {
                                                model.onSetAntigravityWakeModel?(poolItem.pool, nil)
                                            }
                                            Divider()
                                            if poolItem.options.isEmpty {
                                                Button("立即拉取模型列表…") {
                                                    model.onRefreshAntigravityWakeModels?()
                                                }
                                            } else {
                                                ForEach(poolItem.options) { option in
                                                    Button(option.slug) {
                                                        model.onSetAntigravityWakeModel?(poolItem.pool, option.slug)
                                                    }
                                                }
                                            }
                                        } label: {
                                            Text(poolItem.isBusy ? "保存中…" : poolItem.effectiveModelLabel)
                                                .lineLimit(1)
                                        }
                                        .menuStyle(.borderedButton)
                                        .controlSize(.small)
                                        .fixedSize()
                                        .disabled(poolItem.isBusy || model.updatingAntigravityWake)
                                    }
                                    Toggle(poolItem.title, isOn: Binding(
                                        get: { poolItem.enabled },
                                        set: { model.onToggleAntigravityPoolWake?(poolItem.pool, $0) }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .disabled(model.updatingAntigravityWake || model.isBusy)
                                }
                            }
                            .padding(.leading, 8)
                        }
                    }

                    rowDivider

                    HStack(spacing: 8) {
                        Button(model.waking ? "唤醒执行中…" : "手动运行 Antigravity 唤醒…") {
                            model.onRunManualAntigravityWake?()
                        }
                        .controlSize(.small)
                        .disabled(!model.canRunManualAntigravityWake)
                        .accessibilityIdentifier("settings-manual-agy-wake")

                        Button("最近执行详情…") {
                            model.onShowAntigravityExecutionDetails?()
                        }
                        .controlSize(.small)
                        .disabled(model.readingDetails || model.waking)

                        if model.antigravityWakeEnabled {
                            Button(model.refreshingAntigravityWakeModels ? "刷新中…" : "刷新模型列表") {
                                model.onRefreshAntigravityWakeModels?()
                            }
                            .controlSize(.small)
                            .disabled(model.refreshingAntigravityWakeModels || model.updatingAntigravityWake)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private func wakePeriodRow(_ period: AccountManagerModel.WakePeriodItem, service: PanelService) -> some View {
        Button {
            model.onInspectWakePeriod?(service, period.time)
        } label: {
            HStack(spacing: 8) {
                Text(period.time)
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                Spacer()
                Text(period.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.secondary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.readingDetails || model.waking)
        .help(period.details ?? period.text)
    }

    // MARK: - Section 5: Notifications & Diagnostics

    private var notificationsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsGroup(title: "系统通知提醒") {
                settingsRow(title: "启用系统通知", subtitle: "通过 macOS 通知中心接收低额度、恢复与异常提醒") {
                    Toggle("启用系统通知", isOn: Binding(
                        get: { model.notificationsEnabled },
                        set: { model.onSetNotificationsEnabled?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("settings-notifications-enabled")
                }

                rowDivider

                settingsRow(title: "低额度预警（≤ 20% / 5%）", subtitle: "当前账号额度触及低阈值或危急阈值时提醒") {
                    Toggle("低额度预警", isOn: Binding(
                        get: { model.notifyLowQuota },
                        set: { model.onSetNotifyLowQuota?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!model.notificationsEnabled)
                }
                .opacity(model.notificationsEnabled ? 1 : 0.55)

                rowDivider

                settingsRow(title: "额度重置恢复提醒", subtitle: "耗尽或低额度窗口恢复后通知") {
                    Toggle("额度重置恢复提醒", isOn: Binding(
                        get: { model.notifyResetRecovery },
                        set: { model.onSetNotifyResetRecovery?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!model.notificationsEnabled)
                }
                .opacity(model.notificationsEnabled ? 1 : 0.55)

                rowDivider

                settingsRow(title: "定时唤醒失败提醒", subtitle: "自动唤醒时段执行失败或认证异常时提醒") {
                    Toggle("定时唤醒失败提醒", isOn: Binding(
                        get: { model.notifyWakeFailures },
                        set: { model.onSetNotifyWakeFailures?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!model.notificationsEnabled)
                }
                .opacity(model.notificationsEnabled ? 1 : 0.55)

                if !model.monitoredRouteID.isEmpty {
                    rowDivider

                    settingsRow(title: "监控连接断连与恢复", subtitle: "当前监控连接（\(model.monitoredRouteTitle)）发生断连或恢复时提醒") {
                        Toggle("监控连接断连与恢复", isOn: Binding(
                            get: { model.notifyEmeraldOutage },
                            set: { model.onSetNotifyEmeraldOutage?($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!model.notificationsEnabled)
                    }
                    .opacity(model.notificationsEnabled ? 1 : 0.55)
                }
            }

            settingsGroup(title: "诊断与本地统计") {
                settingsRow(title: "Codex 本地用量统计", subtitle: "只读扫描本地 Codex 日志，汇总最近 7 天请求与 Token 活跃度") {
                    Button("查看统计…") { model.onShowLocalUsageStats?() }
                        .controlSize(.small)
                        .disabled(model.readingDetails || model.waking)
                }

                rowDivider

                settingsRow(title: "唤醒执行日志与记录", subtitle: "查看最近一次详细执行日志或历史唤醒记录") {
                    HStack(spacing: 6) {
                        Button("Codex 详情") { model.onShowCodexExecutionDetails?() }
                            .controlSize(.small)
                        Button("Codex 记录") { model.onShowCodexWakeRecords?() }
                            .controlSize(.small)
                        if model.agyAvailable {
                            Button("AGY 详情") { model.onShowAntigravityExecutionDetails?() }
                                .controlSize(.small)
                            Button("AGY 记录") { model.onShowAntigravityWakeRecords?() }
                                .controlSize(.small)
                        }
                    }
                    .disabled(model.readingDetails || model.waking)
                }

                if !model.monitoredRouteID.isEmpty {
                    rowDivider

                    settingsRow(title: "API 连接断连监控", subtitle: "当前监控连接：\(model.monitoredRouteTitle)") {
                        HStack(spacing: 6) {
                            Button("立即检测") { model.onCheckMonitoredRouteNow?() }
                                .controlSize(.small)
                                .disabled(!model.canCheckMonitoredRouteNow)
                            Button("打开断连仪表盘…") { model.onOpenStatistics?() }
                                .controlSize(.small)
                        }
                    }
                }
            }

            settingsGroup(title: "关于") {
                HStack(spacing: 12) {
                    if let icon = AppBrand.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(AppBrand.name)
                                .font(.headline)
                            if !appVersionText.isEmpty {
                                Text(appVersionText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(AppBrand.productDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button("关于窗口…") { model.onShowAbout?() }
                        .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Shared Building Blocks

    @ViewBuilder
    private func settingsGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.055))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
                    )
            )
        }
    }

    private func settingsRow<Control: View>(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
    }

    private var rowDivider: some View {
        Divider().opacity(0.55)
    }

    @ViewBuilder
    private func accountCard(
        id: String,
        group: AccountDisplayGroup,
        icon: String,
        title: String,
        badge: String?,
        isCurrent: Bool,
        wakeEnabledBadge: Bool,
        subtitle: String,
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
                    if wakeEnabledBadge {
                        wakePill
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let onSwitch {
                Button("切换", action: onSwitch)
                    .controlSize(.small)
                    .disabled(model.isBusy)
            }

            moveControls(id: id, title: title, group: group)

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

    @ViewBuilder
    private func moveControls(id: String, title: String, group: AccountDisplayGroup) -> some View {
        if model.accountIDs(in: group).count > 1 {
            HStack(spacing: 2) {
                ForEach(AccountManagerModel.MoveDirection.allCases, id: \.self) { direction in
                    let label = direction == .up ? "上移" : "下移"
                    let symbol = direction == .up ? "arrow.up" : "arrow.down"
                    Button {
                        model.onMoveAccount?(id, group, direction)
                    } label: {
                        Label(label, systemImage: symbol)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 20, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isBusy || model.moveTarget(for: id, in: group, direction: direction) == nil)
                    .help(label)
                    .accessibilityLabel("\(label) \(title)")
                    .accessibilityIdentifier("account-manager-\(symbol)-\(group.rawValue)-\(id)")
                }
            }
        }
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

    private var wakePill: some View {
        HStack(spacing: 3) {
            Image(systemName: "alarm")
                .font(.system(size: 9))
            Text("自动唤醒")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.secondary.opacity(0.11)))
        .help("已在「定时唤醒」中开启每日自动唤醒")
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
