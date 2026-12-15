import AppKit
import SwiftUI

struct PopoverAccountDetails: View {
    @ObservedObject var model: PopoverViewModel
    @Environment(\.popoverPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    private static let accountHeaderHeight: CGFloat = 20
    private static let accountPadding: CGFloat = 8
    private static let accountSpacing: CGFloat = 13

    private var data: PopoverData { model.data }
    private var now: Date { model.now }

    var body: some View {
        switch model.selection.tile {
        case .overview: overview
        case .codex: codex
        case .antigravity: antigravity
        }
    }

    private var codex: some View {
        let accounts = data.codexCards
        return VStack(alignment: .leading, spacing: PopoverLayout.sectionSpacing) {
            VStack(alignment: .leading, spacing: Self.accountSpacing) {
                if accounts.isEmpty { note("暂无 ChatGPT 订阅账号") }
                ForEach(accounts, id: \.name) { account in
                    codexAccount(account)
                }
            }
            if let recommendation = data.codexRecommendation {
                smartSwitchBanner(recommendation, canSwitch: data.canSwitchCodex) {
                    model.onAction(.selectConnection(recommendation.targetID))
                }
            }
            if !data.apiConnections.isEmpty {
                VStack(spacing: 6) {
                    ForEach(data.apiConnections, id: \.name) { connection in
                        apiConnectionRow(connection)
                    }
                }
            }
        }
    }

    private func codexAccount(_ account: AccountCard) -> some View {
        let quota = PopoverQuotaPair(codex: account.quota, now: now)
        let identity = codexIdentity(account)
        return accountBlock(identity, identifier: "codex-account-\(account.name)", canSwitch: data.canSwitchCodex,
                            switchAccount: { model.onAction(.selectConnection(account.name)) },
                            rename: .renameCodex(account.name), canRename: data.canRenameCodex) {
            VStack(spacing: 6) {
                accountHeader(identity) {
                    if let bank = account.bankedReset {
                        resetBadgeLabel(bank).hidden().accessibilityHidden(true)
                    }
                }
                if quota.reportedPeriods.isEmpty {
                    note("尚无额度数据")
                }
                ForEach(quota.reportedPeriods, id: \.self) { period in
                    PopoverQuotaBarRow(layout: .inline(nil), period: period, reading: quota[period], now: now,
                                       pace: data.pace(service: "codex", accountID: account.name, window: period.paceKey))
                }
            }
        }
        // The badge is a sibling of the switch button, with its own hit area.
        .overlay(alignment: .topTrailing) {
            if let bank = account.bankedReset {
                resetBadge(bank, account: PopoverSubscription(account))
                    .frame(height: Self.accountHeaderHeight)
                    .padding(.top, Self.accountPadding)
            }
        }
    }

    @ViewBuilder
    private var antigravity: some View {
        let profiles = data.antigravityProfiles
        let unlinkedQuota = data.antigravityState?.usableSnapshot?.isUnlinked == true
        let isAuthenticated = data.antigravityState?.showsCachedSnapshot == true
            || (data.antigravityState?.status != .authenticationRequired && data.antigravityState?.status != .cliUnavailable)
        if profiles.isEmpty {
            antigravityCurrentSessionCard(profile: nil, showCurrentBadge: isAuthenticated)
        } else {
            VStack(alignment: .leading, spacing: Self.accountSpacing) {
                if unlinkedQuota || !profiles.contains(where: \.isCurrent) {
                    antigravityCurrentSessionCard(profile: nil, showCurrentBadge: isAuthenticated)
                }
                ForEach(profiles) { profile in
                    if profile.isCurrent && !unlinkedQuota {
                        antigravityCurrentSessionCard(profile: profile, showCurrentBadge: true)
                    } else {
                        antigravityInactiveCard(profile: profile)
                    }
                }
            }
        }
    }

    private func antigravityCurrentSessionCard(profile: AntigravityProfileSummary?, showCurrentBadge: Bool) -> some View {
        let state = data.antigravityState
        let presentation = AntigravityQuotaPresentation(state: state, isRefreshing: data.refreshingAntigravity)
        let issue = state?.lastError == nil ? nil : presentation.connectionStatus.help
        let identity = PopoverAccountIdentity(
            title: profile?.effectiveTitle ?? "当前登录",
            email: data.antigravityEmail(for: profile),
            current: showCurrentBadge,
            google: true,
            issue: issue,
            tier: presentation.subscriptionTierLabel,
            switching: profile.map { data.switchingAntigravityID == $0.id } ?? false,
            showsRename: profile != nil
        )
        let cardID = profile.map { "antigravity-account-\($0.id)" } ?? "antigravity-current-session"
        let body = accountFace(current: showCurrentBadge, identifier: cardID, action: nil) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    identity
                    Spacer(minLength: 0)
                    if state?.isStale == true, state?.lastError != nil {
                        PopoverTagBadge("缓存", help: presentation.connectionStatus.help)
                    }
                }
                .frame(height: Self.accountHeaderHeight)
                if state?.lastError == .providerRestricted {
                    antigravityAlertBanner(
                        message: "服务商限制 · 自动请求已暂停",
                        actionTitle: "手动恢复",
                        actionID: "antigravity-recover-current",
                        canAct: !data.refreshingAntigravity && data.antigravityActionStatus == nil
                    ) {
                        model.onAction(.recoverAntigravity)
                    }
                } else if state?.lastError == .rateLimited {
                    antigravityAlertBanner(
                        message: presentation.connectionStatus.text,
                        help: presentation.connectionStatus.help
                    )
                } else if state?.lastError == .unsupportedVersion {
                    antigravityAlertBanner(
                        message: "CLI 版本过旧，请升级至 agy \(AntigravityQuotaCLI.minimumVersionLabel)+",
                        help: presentation.connectionStatus.help
                    )
                }
                if let quota = state?.usableSnapshot {
                    poolSections(quota, profileID: profile?.id)
                    if profile == nil, quota.isUnlinked, !data.antigravityProfiles.isEmpty {
                        antigravityAlertBanner(
                            message: "请确认当前登录的账号归属",
                            actionTitle: data.canEnrollAntigravity ? "收录当前登录" : nil,
                            actionID: "antigravity-associate-current"
                        ) {
                            model.onAction(.enrollCurrentAntigravity)
                        }
                    }
                } else if state?.lastError != .providerRestricted && state?.lastError != .unsupportedVersion {
                    note(data.antigravityActionStatus ?? presentation.emptyListMessage)
                }
            }
        }
        return Group {
            if let profile {
                body.modifier(PopoverAccountEditor(identity: identity, identifier: cardID, canRename: data.canRenameAntigravity) {
                    model.onAction(.renameAntigravity(profile.id))
                })
            } else {
                body.popoverEmailHelp(identity.helpText, containsEmail: identity.hasEmail)
            }
        }
        .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func cautionBanner<Trailing: View>(icon: String, message: String, help: String? = nil,
                                               @ViewBuilder trailing: () -> Trailing) -> some View {
        let tint = Color(nsColor: PopoverStatusColor.caution)
        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 10.5))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.24), lineWidth: 0.75))
        .help(help ?? message)
    }

    private func antigravityAlertBanner(message: String, help: String? = nil, actionTitle: String? = nil,
                                        actionID: String? = nil, canAct: Bool = true,
                                        action: (() -> Void)? = nil) -> some View {
        cautionBanner(icon: "exclamationmark.triangle.fill", message: message, help: help) {
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .buttonStyle(PopoverButtonStyle())
                    .disabled(!canAct)
                    .accessibilityIdentifier(actionID ?? "antigravity-alert-action")
            }
        }
    }

    private func antigravityInactiveCard(profile: AntigravityProfileSummary) -> some View {
        let cached = profile.lastQuotaSnapshot.flatMap { $0.hasQuotaReading ? $0 : nil }
        let identity = PopoverAccountIdentity(
            title: profile.effectiveTitle,
            email: data.antigravityEmail(for: profile),
            current: false,
            google: true,
            issue: nil,
            tier: AntigravityQuotaPresentation.formattedTierLabel(profile.lastQuotaSnapshot?.subscriptionTier),
            switching: data.switchingAntigravityID == profile.id
        )
        let cardID = "antigravity-account-\(profile.id)"
        let canSwitch = data.canSwitchAntigravity && !profile.isCurrentLogin(in: data.antigravityState)
        let switchAction: (() -> Void)? = canSwitch
            ? { model.onAction(.selectAntigravityAccount(profile.id)) }
            : nil
        return accountBlock(
            identity,
            identifier: cardID,
            canSwitch: canSwitch,
            switchAccount: switchAction ?? {},
            rename: .renameAntigravity(profile.id),
            canRename: data.canRenameAntigravity
        ) {
            VStack(alignment: .leading, spacing: 6) {
                accountHeader(identity) {
                    if let cached {
                        PopoverTagBadge(
                            "缓存 · \(QuotaDisplayTime.updatedClockString(cached.fetchedAt))",
                            help: "上次刷新 · \(QuotaDisplayTime.compactTimestamp(cached.fetchedAt))（历史快照，切号后可刷新实时额度）"
                        )
                    }
                }
                if let cached {
                    poolSections(cached, profileID: profile.id, readingTime: cached.fetchedAt, includePace: false)
                } else {
                    Text("暂无历史额度")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func smartSwitchBanner(_ recommendation: SmartSwitchRecommendation,
                                   canSwitch: Bool, action: @escaping () -> Void) -> some View {
        cautionBanner(icon: "arrow.triangle.2.circlepath", message: recommendation.summaryText) {
            Button("一键切换", action: action)
                .font(.system(size: 10.5, weight: .semibold))
                .buttonStyle(PopoverButtonStyle())
                .disabled(!canSwitch)
                .accessibilityIdentifier("smart-switch-\(recommendation.service)-\(recommendation.targetID)")
            Button {
                model.onAction(.dismissSwitchRecommendation(recommendation.dismissKey))
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .help("本周期内不再提示")
            .accessibilityLabel("忽略切换建议")
            .accessibilityIdentifier("smart-switch-dismiss-\(recommendation.service)")
        }
        .accessibilityIdentifier("smart-switch-banner-\(recommendation.service)")
    }

    private func codexIdentity(_ account: AccountCard) -> PopoverAccountIdentity {
        let issue = account.quota.flatMap { $0.error.isEmpty ? nil : $0.error }
        return PopoverAccountIdentity(title: data.codexTitle(account), email: account.email,
                                      current: data.activeCodexName == account.name, issue: issue,
                                      tier: account.plan, switching: data.switchingConnection == account.name)
    }

    private func accountBlock<Content: View>(_ identity: PopoverAccountIdentity, identifier: String, canSwitch: Bool,
                                            switchAccount: @escaping () -> Void, rename: PopoverAction, canRename: Bool,
                                            @ViewBuilder content: () -> Content) -> some View {
        accountFace(current: identity.current, identifier: identifier, action: canSwitch && !identity.current ? switchAccount : nil,
                    content: content)
            .modifier(PopoverAccountEditor(identity: identity, identifier: identifier, canRename: canRename) {
                model.onAction(rename)
            })
            .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func accountFace<Content: View>(current: Bool, identifier: String, verticalPadding: CGFloat = accountPadding,
                                           action: (() -> Void)?, @ViewBuilder content: () -> Content) -> some View {
        let face = content().padding(.horizontal, PopoverLayout.rowInset)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        return Group {
            if let action {
                Button(action: action) { face }.buttonStyle(PopoverRowHoverStyle(cornerRadius: 10))
            } else { face }
        }
        .background { currentAccountBackground(current) }
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func accountHeader<Accessory: View>(_ identity: PopoverAccountIdentity,
                                               @ViewBuilder accessory: () -> Accessory) -> some View {
        var identity = identity
        identity.showsRename = true
        return HStack(spacing: 6) {
            identity
            Spacer(minLength: 0)
            accessory()
        }
        .frame(height: Self.accountHeaderHeight)
    }

    private func resetBadgeLabel(_ bank: BankedResetSnapshot) -> some View {
        let timestamp = now.timeIntervalSince1970
        let expiry = bank.nextExpiry(at: timestamp)
        let count = bank.badgeTitle(at: timestamp)
        let label = expiry.map { "\(count) · \($0.daysLabel)" } ?? count
        return HStack(spacing: 3) {
            Image(systemName: "ticket").accessibilityHidden(true)
            Text(label).monospacedDigit()
        }
        .font(.system(size: 10.5, weight: .medium))
        .fixedSize()
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .foregroundStyle(Color(nsColor: expiry?.badgeColor ?? .secondaryLabelColor))
    }

    private func resetBadge(_ bank: BankedResetSnapshot, account: PopoverSubscription) -> some View {
        let balance = bank.balanceLabel(at: now.timeIntervalSince1970)
        return Button { model.open(.resetCards(account)) } label: { resetBadgeLabel(bank) }
        .buttonStyle(PopoverButtonStyle())
        .help("重置卡 · \(balance)")
        .accessibilityLabel("\(account.email) 重置卡，\(balance)")
        .accessibilityIdentifier("popover-reset-cards-\(account.name)")
    }

    private struct PoolReading: Identifiable {
        let group: AntigravityQuotaGroup
        let quota: PopoverQuotaPair
        let pool: AntigravityPool?
        var id: AntigravityQuotaGroup.ID { group.id }
    }

    private func reportedGroups(_ snapshot: AntigravityQuotaSnapshot?, at time: Date) -> [PoolReading] {
        guard let snapshot else { return [] }
        return snapshot.groups.compactMap { group in
            let quota = PopoverQuotaPair(group: group, fetchedAt: snapshot.fetchedAt, now: time)
            guard !quota.readings.isEmpty else { return nil }
            return PoolReading(group: group, quota: quota, pool: AntigravityPool(groupName: group.name))
        }
    }

    private func compactPools(_ groups: [PoolReading]) -> Bool {
        groups.count <= 2 && Set(groups.compactMap(\.pool)).count == groups.count
            && groups.allSatisfy { $0.quota.additionalBuckets.isEmpty }
    }

    @ViewBuilder
    private func poolSections(
        _ snapshot: AntigravityQuotaSnapshot?,
        profileID: String? = nil,
        readingTime: Date? = nil,
        includePace: Bool = true
    ) -> some View {
        let effectiveNow = readingTime ?? now
        let groups = reportedGroups(snapshot, at: effectiveNow)
        let accountID = snapshot?.quotaAccountID(fallbackProfileID: profileID) ?? AntigravityQuotaSnapshot.currentAccountID
        if groups.isEmpty {
            note("暂无模型额度")
        } else if compactPools(groups) {
            HStack(alignment: .center, spacing: 8) {
                ForEach(groups) { group in
                    if group.id != groups.first?.id {
                        Divider().accessibilityHidden(true)
                    }
                    if let pool = group.pool {
                        HStack(spacing: 5) {
                            PopoverBrandIcon(brand: .pool(pool), size: 13, fallback: "diamond")
                                .help(group.group.description ?? group.group.name)
                            poolRows(group, layout: .compact(pool), accountID: accountID, includePace: includePace, now: effectiveNow)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(groups) { group in
                    Text(group.group.name).font(.system(size: 11, weight: .medium))
                    poolRows(group, layout: .inline(group.pool), accountID: accountID, includePace: includePace, now: effectiveNow)
                }
            }
        }
    }

    private func poolRows(_ group: PoolReading, layout: PopoverQuotaBarRow.Layout,
                          accountID: String, includePace: Bool, now: Date) -> some View {
        VStack(spacing: 6) {
            ForEach(group.quota.reportedPeriods, id: \.self) { period in
                let pace = includePace ? group.pool.flatMap {
                    data.pace(service: "antigravity", accountID: accountID, window: "\($0.wakeKey):\(period.paceKey)")
                } : nil
                PopoverQuotaBarRow(layout: layout, period: period, reading: group.quota[period], now: now, pace: pace)
            }
            ForEach(group.quota.additionalBuckets) { bucket in
                PopoverQuotaBarRow(layout: layout, period: nil, customTitle: bucket.windowTitle,
                                   reading: .init(percent: bucket.remainingPercent, reset: bucket.resetTime), now: now)
            }
        }
    }

    private func apiConnectionRow(_ connection: APIConnection, identifier: String? = nil) -> some View {
        let isEmerald = data.isEmerald(connection)
        let health = data.health(for: connection)
        let phase = health?.phase ?? .unverified
        let current = data.currentAPI?.name == connection.name
        let switching = data.switchingConnection == connection.name
        let requestedAt = health?.observation.map { Date(timeIntervalSince1970: $0.latest.observedAt) }
        let check = "最近请求 " + (requestedAt.map(QuotaDisplayTime.compactTimestamp) ?? "–")
        let help = isEmerald ? data.emerald.helpText(current: current, now: now)
            : ["\(connection.title) · \(phase.label)", current ? "当前路由" : nil, check,
               health?.observation?.latest.resultLabel].compactMap { $0 }.joined(separator: "\n")
        let action: (() -> Void)? = data.canSwitchCodex && !current
            ? { model.onAction(.selectConnection(connection.name)) } : nil
        return accountFace(current: current, identifier: identifier ?? "codex-api-\(connection.name)",
                           verticalPadding: 7, action: action) {
            Group {
                if isEmerald {
                    monitoredHealthLabel(connection, current: current, switching: switching)
                } else {
                    HStack(alignment: .top, spacing: 6) {
                        PopoverBrandIcon(brand: nil, size: 14, fallback: "link")
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(connection.title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                                PopoverHealthDot(phase: phase)
                                Text(phase.label).foregroundStyle(.secondary).fixedSize()
                                if current {
                                    PopoverCurrentBadge()
                                } else if switching {
                                    ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 11, height: 11)
                                }
                                Spacer(minLength: 2)
                            }
                            .frame(height: 16)
                            Text(check).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                                .frame(height: 14)
                        }
                    }
                }
            }
            .padding(.trailing, 24) // Reserve space for the independent trailing details/statistics button.
        }
        .font(.system(size: 10.5))
        .accessibilityHint(current ? "当前路由" : "切换到此 API")
        .help(help)
        .overlay(alignment: .trailing) {
            apiAccessoryButton(connection, isEmerald: isEmerald)
        }
        .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func apiAccessoryButton(_ connection: APIConnection, isEmerald: Bool) -> some View {
        Button {
            if isEmerald { model.onAction(.statistics) }
            else { model.open(.apiHealth(connection.name)) }
        } label: {
            Group {
                if isEmerald {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "info.circle")
                }
            }
            .frame(width: 24, height: 24)
        }
        .buttonStyle(PopoverRowHoverStyle())
        .accessibilityLabel(isEmerald ? "展开 \(connection.title) 断连统计" : "查看 \(connection.title) 连接状态")
        .accessibilityIdentifier(isEmerald ? "emerald-statistics-\(connection.name)" : "api-health-\(connection.name)")
        .help(isEmerald ? "断连统计" : "查看连接状态")
        .padding(.trailing, PopoverLayout.rowInset)
    }

    private func overviewEmeraldRow(_ connection: APIConnection) -> some View {
        apiConnectionRow(connection, identifier: "popover-api-health-\(connection.name)")
    }

    private func monitoredHealthLabel(_ connection: APIConnection, current: Bool, switching: Bool) -> some View {
        let status = data.emerald
        return HStack(spacing: 6) {
            PopoverBrandIcon(brand: nil, size: 14, fallback: "link")
            Text(connection.title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            if current {
                PopoverCurrentBadge()
            } else if switching {
                ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 11, height: 11)
            }
            Spacer(minLength: 8)
            PopoverHealthDot(phase: status.phase)
            Text(status.inlineStatus(now: now))
                .monospacedDigit().lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(status.phase == .failed ? Color(nsColor: PopoverStatusColor.critical) : Color.secondary)
        }
        .frame(minHeight: 18)
    }

    private var overview: some View {
        let usableAgySnapshot = data.antigravityState?.usableSnapshot
        let hasAnyAntigravity = usableAgySnapshot != nil
        return VStack(alignment: .leading, spacing: PopoverLayout.overviewDividerSpacing) {
            if data.codexCards.isEmpty && !hasAnyAntigravity && data.apiConnections.isEmpty {
                PopoverMenuRow("添加账号…", arrow: true, identifier: "popover-first-account") {
                    model.onAction(.manageAccounts)
                }
                if data.wakeTimes.isEmpty { note("添加后可按需配置唤醒计划。") }
            }
            overviewSection(.codex) {
                if data.codexCards.isEmpty { note("暂无 ChatGPT 订阅账号") }
                ForEach(data.codexCards, id: \.name) { account in
                    let identity = codexIdentity(account)
                    let action: (() -> Void)? = data.canSwitchCodex && !identity.current
                        ? { model.onAction(.selectConnection(account.name)) } : nil
                    overviewAccount(identity, identifier: "overview-codex-account-\(account.name)", action: action) {
                        let quota = PopoverQuotaPair(codex: account.quota, now: now)
                        HStack(spacing: 5) {
                            if quota.reportedPeriods.isEmpty {
                                Text("–").foregroundStyle(.secondary)
                            }
                            ForEach(quota.reportedPeriods, id: \.self) { period in
                                Text(period.title).font(.system(size: 10)).foregroundStyle(.secondary)
                                summaryPercent(quota[period])
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(quota.reportedPeriods.isEmpty ? "尚无额度数据" : quota.reportedSummary)
                    }
                }
                if let emerald = data.emerald.connection { overviewEmeraldRow(emerald) }
            }
            PopoverOverviewDivider()

            overviewSection(.antigravity) {
                let state = data.antigravityState
                let presentation = AntigravityQuotaPresentation(state: state, isRefreshing: data.refreshingAntigravity)
                let profiles = data.antigravityProfiles
                let unlinkedQuota = usableAgySnapshot?.isUnlinked == true
                if profiles.isEmpty || profiles.count == 1 && profiles[0].isCurrent && !unlinkedQuota {
                    let single = profiles.first
                    if state?.lastError == .providerRestricted || usableAgySnapshot != nil || single != nil {
                        overviewCurrentAntigravityRow(profile: single, currentBadge: false, state: state,
                                                      presentation: presentation, fallbackText: "点击刷新")
                    } else {
                        note(data.antigravityActionStatus ?? presentation.emptyListMessage)
                    }
                } else {
                    if let quota = usableAgySnapshot, unlinkedQuota || !profiles.contains(where: \.isCurrent) {
                        overviewAccount(PopoverAccountIdentity(title: "当前登录", email: data.antigravityEmail(for: nil), google: true,
                                                               tier: presentation.subscriptionTierLabel),
                                        identifier: "overview-antigravity-account-cli",
                                        action: { model.select(.antigravity) }) {
                            poolSummary(quota)
                        }
                    }
                    ForEach(profiles) { profile in
                        if profile.isCurrent && !unlinkedQuota {
                            overviewCurrentAntigravityRow(profile: profile, currentBadge: true, state: state,
                                                          presentation: presentation, fallbackText: presentation.emptyListMessage)
                        } else {
                            let cached = profile.lastQuotaSnapshot.flatMap { $0.hasQuotaReading ? $0 : nil }
                            let identity = PopoverAccountIdentity(
                                title: profile.effectiveTitle, email: data.antigravityEmail(for: profile), current: false, google: true,
                                issue: cached.map { "上次刷新 · \(QuotaDisplayTime.compactTimestamp($0.fetchedAt))" } ?? "暂无历史额度",
                                tier: AntigravityQuotaPresentation.formattedTierLabel(profile.lastQuotaSnapshot?.subscriptionTier),
                                switching: data.switchingAntigravityID == profile.id
                            )
                            let switchAction: (() -> Void)? = data.canSwitchAntigravity && !profile.isCurrentLogin(in: state)
                                ? { model.onAction(.selectAntigravityAccount(profile.id)) } : nil
                            overviewAccount(identity, identifier: "overview-antigravity-account-\(profile.id)", action: switchAction) {
                                if let cached {
                                    HStack(spacing: 4) {
                                        poolSummary(cached, readingTime: cached.fetchedAt).opacity(0.68)
                                        Text("缓存").font(.system(size: 9.5)).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text("暂无历史额度").font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func overviewCurrentAntigravityRow(profile: AntigravityProfileSummary?, currentBadge: Bool,
                                               state: AntigravityQuotaState?,
                                               presentation: AntigravityQuotaPresentation,
                                               fallbackText: String) -> some View {
        let restricted = state?.lastError == .providerRestricted
        let quota = state?.usableSnapshot
        let issue: String? = restricted ? presentation.connectionStatus.help
            : (quota != nil ? (state?.lastError == nil ? nil : presentation.connectionStatus.help)
               : (currentBadge ? (state?.lastError == nil ? nil : presentation.connectionStatus.help) : presentation.emptyListMessage))
        let identity = PopoverAccountIdentity(
            title: profile?.effectiveTitle ?? "当前登录", email: data.antigravityEmail(for: profile), current: currentBadge, google: true,
            issue: issue, tier: presentation.subscriptionTierLabel,
            switching: currentBadge && profile.map { data.switchingAntigravityID == $0.id } ?? false
        )
        let rowID = profile.map { "overview-antigravity-account-\($0.id)" } ?? "overview-antigravity-account-cli"
        return overviewAccount(identity, identifier: rowID, action: { model.select(.antigravity) }) {
            if restricted {
                Text("自动请求已暂停").font(.system(size: 11)).foregroundStyle(.orange)
            } else if let quota {
                poolSummary(quota)
            } else {
                Text(fallbackText).font(.system(size: currentBadge ? 10.5 : 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func overviewSection<Rows: View>(_ tile: PopoverTile, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { model.select(tile) } label: {
                HStack(spacing: 6) {
                    PopoverBrandIcon(brand: tile.brand, size: 12)
                    Text(tile.title).font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 4)
                    Text("剩余额度").font(.system(size: 10.5)).fixedSize()
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .frame(width: 8).accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .frame(height: 24)
                .padding(.horizontal, PopoverLayout.rowInset)
            }
            .buttonStyle(PopoverRowHoverStyle())
            .padding(.horizontal, -PopoverLayout.rowInset)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("overview-\(tile.rawValue)")
            VStack(alignment: .leading, spacing: 4, content: rows)
        }
    }

    private func overviewAccount<Reading: View>(_ identity: PopoverAccountIdentity, identifier: String,
                                                action: (() -> Void)?, @ViewBuilder reading: () -> Reading) -> some View {
        accountFace(current: identity.current, identifier: identifier, action: action) {
            let quotas = reading()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    identity.frame(minWidth: 90, idealWidth: 90, alignment: .leading)
                    Spacer(minLength: 0)
                    quotas.fixedSize()
                }
                .frame(minHeight: 20)
                VStack(alignment: .leading, spacing: 4) {
                    identity.frame(height: 20)
                    quotas.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .popoverEmailHelp(identity.helpText, containsEmail: identity.hasEmail)
        .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func summaryPercent(_ quota: PopoverQuotaReading) -> some View {
        let warning = quota.warning
        return Text(quota.percentText).monospacedDigit().lineLimit(1)
            .font(.system(size: 11.5, weight: warning == nil ? .regular : .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(quota.colorScale.labelColor(in: colorScheme))
    }

    @ViewBuilder
    private func poolSummary(_ snapshot: AntigravityQuotaSnapshot?, readingTime: Date? = nil) -> some View {
        let groups = reportedGroups(snapshot, at: readingTime ?? now)
        if groups.isEmpty {
            Text("暂无模型额度").font(.system(size: 10.5)).foregroundStyle(.secondary)
        } else if compactPools(groups) {
            HStack(spacing: 8) {
                ForEach(groups) { group in
                    HStack(spacing: 3) {
                        if let pool = group.pool { PopoverBrandIcon(brand: .pool(pool), size: 12, fallback: "diamond") }
                        ForEach(group.quota.reportedPeriods, id: \.self) { period in
                            Text(period == .weekly ? "周" : period.title).font(.system(size: 9)).foregroundStyle(.secondary)
                            summaryPercent(group.quota[period])
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(group.group.name) \(group.quota.reportedSummary)")
                }
            }
        } else {
            VStack(alignment: .trailing, spacing: 3) {
                ForEach(groups) { group in
                    Text("\(group.group.name) · \(group.quota.reportedSummary)")
                        .font(.system(size: 10.5)).multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.vertical, 3)
    }

    @ViewBuilder private func currentAccountBackground(_ current: Bool) -> some View {
        if current {
            RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: palette.accent).opacity(0.085))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct PopoverAccountEditor: ViewModifier {
    let identity: PopoverAccountIdentity
    let identifier: String
    let canRename: Bool
    let rename: () -> Void

    func body(content: Content) -> some View {
        content
            .popoverEmailHelp(identity.helpText, containsEmail: identity.hasEmail)
            // Place the pencil beside the name with its own hit area outside the switch button.
            .overlayPreferenceValue(PopoverRenameAnchor.self) { anchor in
                GeometryReader { geometry in
                    if let anchor {
                        let frame = geometry[anchor]
                        Button(action: rename) {
                            Image(systemName: "pencil")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: frame.width, height: frame.height)
                        }
                        .buttonStyle(PopoverRowHoverStyle())
                        .disabled(!canRename)
                        .help("修改显示名称")
                        .accessibilityLabel("修改 \(identity.title) 的显示名称")
                        .accessibilityIdentifier("\(identifier)-rename")
                        .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
    }
}

private struct PopoverRenameAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private struct PopoverAccountIdentity: View {
    let title: String
    var email: String? = nil
    var current = false
    var google = false
    var issue: String? = nil
    var tier: String? = nil
    var switching = false
    var showsRename = false

    var hasEmail: Bool { email?.contains("@") == true }

    var helpText: String {
        [email ?? title, google ? tier : nil, issue, switching ? "正在切换账户…" : nil].compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: 5) {
            PopoverBrandIcon(brand: PopoverBrand.account(email: email ?? "", googleAccount: google), size: 14)
            Text(title).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            if showsRename {
                Color.clear.frame(width: 20, height: 20)
                    .anchorPreference(key: PopoverRenameAnchor.self, value: .bounds) { $0 }
                    .accessibilityHidden(true)
            }
            if current {
                PopoverCurrentBadge()
            } else if switching {
                ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 11, height: 11)
            }
            tierLabel
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, tier, current ? "当前账户" : nil, switching ? "正在切换账户" : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，"))
        .accessibilityHint(helpText)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private var tierLabel: some View {
        if let tier, !tier.isEmpty {
            Text("· \(tier)").font(.system(size: 10.5)).foregroundStyle(.secondary)
                .lineLimit(1).fixedSize(horizontal: !google, vertical: false)
        }
    }
}

private struct PopoverPillBadge: View {
    let text: String
    let tint: Color
    var backgroundOpacity: Double = 0.11
    var horizontalPadding: CGFloat = 5

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 1)
            .background(tint.opacity(backgroundOpacity), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

private struct PopoverCurrentBadge: View {
    @Environment(\.popoverPalette) private var palette
    var body: some View {
        PopoverPillBadge(text: "当前", tint: Color(nsColor: palette.accent), backgroundOpacity: 0.10, horizontalPadding: 4)
    }
}

private struct PopoverTagBadge: View {
    let text: String
    var helpText: String? = nil
    init(_ text: String, help: String? = nil) { self.text = text; self.helpText = help }
    var body: some View { PopoverPillBadge(text: text, tint: .secondary).help(helpText ?? text) }
}

private struct PopoverQuotaBarRow: View {
    enum Layout {
        case compact(AntigravityPool)
        case inline(AntigravityPool?)

        var isCompact: Bool { if case .compact = self { return true }; return false }
        var pool: AntigravityPool? {
            switch self {
            case .compact(let p): return p
            case .inline(let p): return p
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    let layout: Layout
    let period: PopoverQuotaPeriod?
    var customTitle: String? = nil
    let reading: PopoverQuotaReading
    let now: Date
    var pace: QuotaPaceForecast? = nil

    var body: some View {
        let isCompact = layout.isCompact
        let pool = layout.pool
        let title = period?.title ?? customTitle ?? ""
        let label = isCompact && period == .weekly ? "周" : title
        let baseHelp = isCompact && pool != nil
            ? "\(pool!.title) · \(title)重置：\(reading.resetHelp)"
            : "\(title)重置：\(reading.resetHelp)"
        let fullHelp = pace.map { baseHelp + "\n" + $0.detailHelp(now: now) } ?? baseHelp
        let paceA11y = pace.map { "，\($0.compactSummary(now: now))" } ?? ""
        let resetTint: Color = pace?.status == .projectedDepletion ? Color(nsColor: PopoverStatusColor.caution) : .secondary
        let a11yValue: String = {
            if isCompact {
                let text = reading.compactResetText(for: period, now: now)
                return reading.percentText + (text == "–" ? "，重置时间待确认" : "，\(text)") + paceA11y
            }
            let reset = reading.resetText(for: period, now: now)
            return reading.percentText + (reset.isEmpty ? (pool == nil ? "" : "，重置时间待确认") : "，\(reset)") + paceA11y
        }()

        HStack(spacing: isCompact ? 4 : 7) {
            Text(label)
                .font(.system(size: isCompact ? 10.5 : 11))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .frame(width: customTitle != nil ? nil : (isCompact && period != .thirtyDay ? 16 : 32), alignment: .leading)
            PopoverMeter(reading: reading)
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: 6)
            Text(reading.percentText)
                .font(.system(size: isCompact ? 10.5 : 11, weight: .semibold))
                .lineLimit(1).fixedSize(horizontal: true, vertical: false).monospacedDigit()
                .foregroundStyle(reading.colorScale.labelColor(in: colorScheme))
                .frame(width: isCompact ? 30 : 35, alignment: .trailing)
            resetColumn(isCompact: isCompact, pool: pool, tint: resetTint)
        }
        .frame(minHeight: isCompact && period == .weekly ? 22 : 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([pool?.title, "\(title)剩余额度"].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue(a11yValue)
        .help(fullHelp)
    }

    @ViewBuilder
    private func resetColumn(isCompact: Bool, pool: AntigravityPool?, tint: Color) -> some View {
        if isCompact {
            let lines = reading.compactResetLines(for: period, now: now)
            Group {
                if let secondary = lines.secondary {
                    VStack(alignment: .trailing, spacing: 0) { Text(lines.primary); Text(secondary) }
                        .font(.system(size: 9)).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(lines.primary).font(.system(size: 9.5))
                }
            }
            .monospacedDigit().foregroundStyle(tint).lineLimit(1).frame(width: 34, alignment: .trailing)
        } else {
            let reset = reading.resetText(for: period, now: now)
            Text(reset.isEmpty && pool != nil ? "–" : reset)
                .font(.system(size: 10.5)).monospacedDigit().foregroundStyle(tint)
                .lineLimit(1).frame(width: 78, alignment: .trailing)
        }
    }
}
