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
        var identity = codexIdentity(account)
        identity.tier = account.plan
        return accountBlock(identity, identifier: "codex-account-\(account.name)", canSwitch: data.canSwitchCodex,
                            switchAccount: { model.onAction(.selectConnection(account.name)) },
                            rename: .renameCodex(account.name), canRename: data.canRenameCodex) {
            VStack(spacing: 6) {
                accountHeader(identity) {
                    if let bank = account.bankedReset {
                        resetBadgeLabel(bank).hidden().accessibilityHidden(true)
                    }
                }
                PopoverInlineQuota(period: .fiveHour, reading: quota.fiveHour, now: now,
                                   pace: data.pace(service: "codex", accountID: account.name, window: "5h"))
                PopoverInlineQuota(period: .weekly, reading: quota.weekly, now: now,
                                   pace: data.pace(service: "codex", accountID: account.name, window: "weekly"))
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

    private var antigravity: some View {
        let profiles = data.antigravityProfiles
        if profiles.isEmpty {
            return AnyView(antigravityCurrentSessionCard(profile: nil, showCurrentBadge: false))
        }
        return AnyView(VStack(alignment: .leading, spacing: Self.accountSpacing) {
            ForEach(profiles) { profile in
                if profile.isCurrent {
                    antigravityCurrentSessionCard(profile: profile, showCurrentBadge: profiles.count > 1)
                } else {
                    antigravityInactiveCard(profile: profile)
                }
            }
        })
    }

    private func antigravityCurrentSessionCard(profile: AntigravityProfileSummary?, showCurrentBadge: Bool) -> some View {
        let state = data.antigravityState
        let presentation = AntigravityQuotaPresentation(state: state, isRefreshing: data.refreshingAntigravity)
        let issue = state?.lastError == nil ? nil : presentation.connectionStatus.help
        let identity = PopoverAccountIdentity(
            title: profile?.effectiveTitle ?? "当前 CLI",
            email: profile?.email,
            current: showCurrentBadge,
            google: true,
            issue: issue,
            tier: presentation.subscriptionTierLabel,
            switching: profile.map { data.switchingAntigravityID == $0.id } ?? false,
            showsRename: profile != nil
        )
        let cardID = profile.map { "antigravity-account-\($0.id)" } ?? "antigravity-current-session"
        let body = accountFace(current: showCurrentBadge, identifier: cardID, action: nil) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    identity
                    Spacer(minLength: 0)
                    if state?.isStale == true, state?.lastError != nil {
                        Text("缓存")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: Self.accountHeaderHeight)
                if state?.lastError == .providerRestricted {
                    HStack {
                        Text("服务商限制 · 自动请求已暂停")
                            .foregroundStyle(.orange)
                        Spacer(minLength: 4)
                        Button("手动恢复检查") { model.onAction(.recoverAntigravity) }
                            .buttonStyle(.borderless)
                            .disabled(data.refreshingAntigravity || data.antigravityActionStatus != nil)
                            .accessibilityIdentifier("antigravity-recover-current")
                    }
                    .font(.caption)
                }
                if let quota = state?.snapshot,
                   state?.status != .authenticationRequired,
                   state?.status != .cliUnavailable {
                    poolSections(quota, profileID: profile?.id)
                } else if state?.lastError != .providerRestricted {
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
                body
            }
        }
        .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func antigravityInactiveCard(profile: AntigravityProfileSummary) -> some View {
        let cached = profile.lastQuotaSnapshot
        let identity = PopoverAccountIdentity(
            title: profile.effectiveTitle,
            email: profile.email,
            current: false,
            google: true,
            issue: nil,
            tier: cached?.subscriptionTier.map {
                $0.replacingOccurrences(of: "Google AI ", with: "", options: [.anchored, .caseInsensitive]).lowercased()
            },
            switching: data.switchingAntigravityID == profile.id
        )
        let cardID = "antigravity-account-\(profile.id)"
        let switchAction: (() -> Void)? = data.canSwitchAntigravity
            ? { model.onAction(.selectAntigravityAccount(profile.id)) }
            : nil
        return accountBlock(
            identity,
            identifier: cardID,
            canSwitch: data.canSwitchAntigravity,
            switchAccount: switchAction ?? {},
            rename: .renameAntigravity(profile.id),
            canRename: data.canRenameAntigravity
        ) {
            VStack(alignment: .leading, spacing: 6) {
                accountHeader(identity) {
                    if let cached {
                        Text("缓存 · \(QuotaDisplayTime.compactTimestamp(cached.fetchedAt))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if let cached {
                    poolSummary(cached)
                        .opacity(0.75)
                } else {
                    Text("切换后可查额度")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func smartSwitchBanner(_ recommendation: SmartSwitchRecommendation,
                                   canSwitch: Bool,
                                   action: @escaping () -> Void) -> some View {
        let tint = Color(nsColor: PopoverStatusColor.caution)
        return HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(recommendation.summaryText)
                .font(.system(size: 10.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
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
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.24), lineWidth: 0.75))
        .accessibilityIdentifier("smart-switch-banner-\(recommendation.service)")
    }

    private func codexIdentity(_ account: AccountCard) -> PopoverAccountIdentity {
        let issue = account.quota.flatMap { $0.error.isEmpty ? nil : $0.error }
        return PopoverAccountIdentity(title: data.codexTitle(account), email: account.email,
                                      current: data.activeCodexName == account.name, issue: issue,
                                      switching: data.switchingConnection == account.name)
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

    private func poolSections(_ snapshot: AntigravityQuotaSnapshot?, profileID: String? = nil) -> some View {
        VStack(spacing: 4) {
            ForEach(AntigravityPool.allCases, id: \.self) { pool in
                if pool != AntigravityPool.allCases.first {
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.45))
                        .frame(height: 0.5)
                        .accessibilityHidden(true)
                }

                let reading = PopoverQuotaPair(pool: pool, quota: snapshot, now: now)
                let accountID = snapshot?.profileID ?? profileID ?? snapshot?.accountID ?? AntigravityQuotaSnapshot.currentAccountID
                HStack(alignment: .center, spacing: 8) {
                    PopoverBrandIcon(brand: .pool(pool), size: 14, fallback: "diamond")
                        .foregroundStyle(.secondary)
                        .help(pool.group(in: snapshot)?.description ?? pool.title)
                    VStack(spacing: 3) {
                        PopoverInlineQuota(period: .fiveHour, reading: reading.fiveHour, now: now, pool: pool,
                                           pace: data.pace(service: "antigravity", accountID: accountID, window: "\(pool.wakeKey):5h"))
                        PopoverInlineQuota(period: .weekly, reading: reading.weekly, now: now, pool: pool,
                                           pace: data.pace(service: "antigravity", accountID: accountID, window: "\(pool.wakeKey):weekly"))
                    }
                }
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
        let agyUnavailable = data.antigravityState?.status == .authenticationRequired || data.antigravityState?.status == .cliUnavailable
        let hasAnyAntigravity = !agyUnavailable && data.antigravityState?.snapshot != nil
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
                        quotaSummary(PopoverQuotaPair(codex: account.quota, now: now))
                    }
                }
                if let emerald = data.emerald.connection { overviewEmeraldRow(emerald) }
            }
            PopoverOverviewDivider()

            overviewSection(.antigravity) {
                let state = data.antigravityState
                let presentation = AntigravityQuotaPresentation(state: state, isRefreshing: data.refreshingAntigravity)
                let profiles = data.antigravityProfiles
                if profiles.count <= 1 {
                    let single = profiles.first
                    let title = single?.effectiveTitle ?? "当前 CLI"
                    let rowID = single.map { "overview-antigravity-account-\($0.id)" } ?? "overview-antigravity-account-cli"
                    if state?.lastError == .providerRestricted {
                        overviewAccount(PopoverAccountIdentity(title: title, email: single?.email, google: true,
                                                               issue: presentation.connectionStatus.help,
                                                               tier: presentation.subscriptionTierLabel),
                                        identifier: rowID,
                                        action: { model.select(.antigravity) }) {
                            Text("自动请求已暂停")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                        }
                    } else if !agyUnavailable, let quota = state?.snapshot {
                        overviewAccount(PopoverAccountIdentity(title: title, email: single?.email, google: true,
                                                               issue: state?.lastError == nil ? nil : presentation.connectionStatus.help,
                                                               tier: presentation.subscriptionTierLabel),
                                        identifier: rowID,
                                        action: { model.select(.antigravity) }) {
                            poolSummary(quota)
                        }
                    } else if let single {
                        overviewAccount(PopoverAccountIdentity(title: single.effectiveTitle, email: single.email, google: true,
                                                               issue: presentation.emptyListMessage),
                                        identifier: rowID,
                                        action: { model.select(.antigravity) }) {
                            Text("点击刷新")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        note(data.antigravityActionStatus ?? presentation.emptyListMessage)
                    }
                } else {
                    ForEach(profiles) { profile in
                        let rowID = "overview-antigravity-account-\(profile.id)"
                        if profile.isCurrent {
                            let identity = PopoverAccountIdentity(
                                title: profile.effectiveTitle,
                                email: profile.email,
                                current: true,
                                google: true,
                                issue: state?.lastError == nil ? nil : presentation.connectionStatus.help,
                                tier: presentation.subscriptionTierLabel,
                                switching: data.switchingAntigravityID == profile.id
                            )
                            overviewAccount(identity, identifier: rowID, action: { model.select(.antigravity) }) {
                                if state?.lastError == .providerRestricted {
                                    Text("自动请求已暂停").font(.system(size: 11)).foregroundStyle(.orange)
                                } else if !agyUnavailable, let quota = state?.snapshot {
                                    poolSummary(quota)
                                } else {
                                    Text(presentation.emptyListMessage).font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            let cached = profile.lastQuotaSnapshot
                            let identity = PopoverAccountIdentity(
                                title: profile.effectiveTitle,
                                email: profile.email,
                                current: false,
                                google: true,
                                issue: cached.map { "缓存 · \(QuotaDisplayTime.compactTimestamp($0.fetchedAt))" } ?? "切换后可查额度",
                                tier: nil,
                                switching: data.switchingAntigravityID == profile.id
                            )
                            let switchAction: (() -> Void)? = data.canSwitchAntigravity
                                ? { model.onAction(.selectAntigravityAccount(profile.id)) }
                                : nil
                            overviewAccount(identity, identifier: rowID, action: switchAction) {
                                if let cached {
                                    HStack(spacing: 4) {
                                        poolSummary(cached).opacity(0.68)
                                        Text("缓存").font(.system(size: 9.5)).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Text("切换后可查").font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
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
                    Text("5h / 周").font(.system(size: 10.5)).fixedSize()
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
            let quotas = reading().fixedSize()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    identity.frame(minWidth: 90, idealWidth: 90, alignment: .leading)
                    Spacer(minLength: 0)
                    quotas
                }
                .frame(height: 20)
                VStack(alignment: .leading, spacing: 4) {
                    identity.frame(height: 20)
                    quotas.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .popoverEmailHelp(identity.helpText, containsEmail: identity.hasEmail)
        .padding(.horizontal, -PopoverLayout.rowInset)
    }

    private func quotaSummary(_ quota: PopoverQuotaPair) -> some View {
        HStack(spacing: 3) {
            summaryPercent(quota.fiveHour).frame(width: 38, alignment: .trailing)
            Text("/").font(.system(size: 10)).foregroundStyle(.tertiary)
                .fixedSize().accessibilityHidden(true)
            summaryPercent(quota.weekly).frame(width: 38, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quota.summary)
    }

    private func summaryPercent(_ quota: PopoverQuotaReading) -> some View {
        let warning = quota.warning
        return Text(quota.percentText).monospacedDigit().lineLimit(1)
            .font(.system(size: 11.5, weight: warning == nil ? .regular : .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(quota.colorScale.labelColor(in: colorScheme))
    }

    private func poolSummary(_ snapshot: AntigravityQuotaSnapshot?) -> some View {
        HStack(spacing: 12) {
            ForEach(AntigravityPool.allCases, id: \.self) { pool in
                let quota = PopoverQuotaPair(pool: pool, quota: snapshot, now: now)
                HStack(spacing: 4) {
                    PopoverBrandIcon(brand: .pool(pool), size: 12, fallback: "diamond")
                    quotaSummary(quota)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(pool.title) \(quota.summary)")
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
                .truncationMode(google ? .middle : .tail)
            if showsRename {
                Color.clear.frame(width: 20, height: 20)
                    .anchorPreference(key: PopoverRenameAnchor.self, value: .bounds) { $0 }
                    .accessibilityHidden(true)
            }
            if google { tierLabel }
            if current {
                PopoverCurrentBadge()
            } else if switching {
                ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 11, height: 11)
            }
            if !google { tierLabel }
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

private struct PopoverCurrentBadge: View {
    @Environment(\.popoverPalette) private var palette

    var body: some View {
        let accent = Color(nsColor: palette.accent)
        Text("当前")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(accent)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

private struct PopoverInlineQuota: View {
    @Environment(\.colorScheme) private var colorScheme
    let period: PopoverQuotaPeriod
    let reading: PopoverQuotaReading
    let now: Date
    var pool: AntigravityPool? = nil
    var pace: QuotaPaceForecast? = nil

    var body: some View {
        let reset = reading.resetText(for: period, now: now)
        let resetLabel = reset.isEmpty && pool != nil ? "–" : reset
        let label = pool == nil ? period.rawValue : (period == .fiveHour ? "5h" : "周")
        let baseHelp = "\(period.rawValue)重置：\(reading.resetHelp)"
        let fullHelp = pace.map { baseHelp + "\n" + $0.detailHelp(now: now) } ?? baseHelp
        let paceA11y = pace.map { "，\($0.compactSummary(now: now))" } ?? ""
        HStack(spacing: 7) {
            Text(label).font(.system(size: 11))
                .foregroundStyle(Color(nsColor: pool == nil ? .labelColor : .secondaryLabelColor))
                .lineLimit(1)
                .frame(width: pool == nil ? 35 : 24, alignment: .leading)
            PopoverMeter(reading: reading).frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: 6)
            Text(reading.percentText).font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .monospacedDigit()
                .foregroundStyle(reading.colorScale.labelColor(in: colorScheme)).frame(width: 35, alignment: .trailing)
            let resetTint: Color = pace?.status == .projectedDepletion
                ? Color(nsColor: PopoverStatusColor.caution)
                : .secondary
            Text(resetLabel).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(resetTint)
                .lineLimit(1).frame(width: 78, alignment: .trailing)
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([pool?.title, "\(period.rawValue)剩余额度"].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue(reading.percentText + (reset.isEmpty ? (pool == nil ? "" : "，重置时间待确认") : "，\(reset)") + paceA11y)
        .help(fullHelp)
    }
}
