import Foundation

extension DesktopCardSnapshot {
    init(popover data: PopoverData, now: Date = Date(), projectRoot: URL? = PopoverViewModel.projectRoot) {
        // Configured aliases without a home follow the default CLI login. Backend-only aliases are independent profiles.
        let sharedAliases = Set(PopoverViewModel.configuredCodexAccounts(in: projectRoot)
            .filter { $0.codex_home == nil }.map(\.name))
        let codex = data.codexCards.map { account in
            let quota = PopoverQuotaPair(codex: account.quota, now: now)
            return CodexWidgetAccount(id: account.name, name: data.codexTitle(account),
                                      providerIcon: PopoverBrand.account(email: account.email, googleAccount: false)?.rawValue,
                                      isCurrent: account.name == data.activeCodexName,
                                      fiveHourPercent: quota.fiveHour.percent, weeklyPercent: quota.weekly.percent,
                                      thirtyDayPercent: quota.thirtyDay.percent,
                                      isSavedOAuth: account.hasOAuthIdentity && !sharedAliases.contains(account.name))
        }
        var antigravity: [AntigravityWidgetAccount] = []
        if let state = data.antigravityState,
           let quota = state.usableSnapshot {
            let gemini = PopoverQuotaPair(pool: .gemini, quota: quota, now: now).desktopQuota
            let claude = PopoverQuotaPair(pool: .claudeGPT, quota: quota, now: now).desktopQuota
            let profile = data.desktopAntigravityProfile
            let agyTitle = profile?.effectiveTitle ?? "当前 CLI"
            antigravity = [
                AntigravityWidgetAccount(id: AntigravityQuotaSnapshot.currentAccountID, name: agyTitle,
                                         providerIcon: nil, isCurrent: true,
                                         gemini5h: gemini.fiveHour, geminiWeekly: gemini.weekly,
                                         claude5h: claude.fiveHour, claudeWeekly: claude.weekly,
                                         geminiThirtyDay: gemini.thirtyDay, claudeThirtyDay: claude.thirtyDay,
                                         geminiAdditionalWindows: gemini.additionalWindows.isEmpty ? nil : gemini.additionalWindows,
                                         claudeAdditionalWindows: claude.additionalWindows.isEmpty ? nil : claude.additionalWindows),
            ]
        }
        let wake = (data.today(.codex) ?? data.today(.antigravity))?.text ?? "–"
        let monitor = data.emerald.connection.map { connection in
            let checkedTime = data.emerald.health?.checkedAt.map(DesktopCardTimeFormat.clockString)
            let connected: Bool?
            switch data.emerald.phase {
            case .verified: connected = true
            case .failed: connected = false
            case .detecting, .unverified: connected = nil
            }
            return WidgetMonitoredRoute(title: connection.title, connected: connected,
                                        statusText: data.emerald.status, checkedTimeText: checkedTime)
        }
        let apiActive = data.snapshot.currentIsAPI == true

        self.init(updatedAt: now, codexAccounts: codex,
                  preferredCodexID: apiActive ? data.subscription?.name : nil,
                  isAPIRouteActive: apiActive, monitoredRoute: monitor,
                  antigravityAccounts: antigravity,
                  hasMultipleAntigravityProfiles: data.antigravityProfiles.count > 1 ? true : nil,
                  wakeSummaryText: "唤醒 " + wake.replacingOccurrences(of: "今日完成 ", with: ""))
    }
}

extension PopoverData {
    var desktopAntigravityProfile: AntigravityProfileSummary? {
        guard let quota = antigravityState?.usableSnapshot else { return nil }
        if let owner = quota.profileID { return antigravityProfiles.first { $0.id == owner } }
        return quota.isUnlinked ? nil : antigravityProfiles.first(where: \.isCurrent)
    }

    func orbCandidates(for snapshot: DesktopCardSnapshot, now: Date) -> [DesktopOrbCandidate] {
        snapshot.orbCandidates.map { source in
            var candidate = source
            let readings: PopoverQuotaPair
            switch source.pool {
            case .codex:
                let quota = codexCards.first { $0.name == source.accountID }?.quota
                readings = PopoverQuotaPair(codex: quota, now: now)
                candidate.updatedAt = quota?.updatedAt.map(Date.init(timeIntervalSince1970:))
                candidate.isCached = quota?.stale == true || quota?.error.isEmpty == false || codexError != nil
            case .gemini, .claude:
                let state = antigravityState
                let quota = state?.usableSnapshot
                let pool: AntigravityPool = source.pool == .gemini ? .gemini : .claudeGPT
                readings = PopoverQuotaPair(pool: pool, quota: quota, now: now)
                candidate.updatedAt = quota?.fetchedAt
                candidate.isCached = state?.isStale == true || state?.lastError != nil
            }
            candidate.isEstimated = readings.readings.contains(where: \.estimated)
            return candidate
        }
    }
}
