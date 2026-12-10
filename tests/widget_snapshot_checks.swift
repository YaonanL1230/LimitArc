import Foundation

func checkQuotaColorScale() {
    let boundaries: [(Int?, QuotaColorScale)] = [
        (nil, .missing), (0, .critical), (5, .critical), (6, .low), (19, .low),
        (20, .amber), (39, .amber), (40, .abundant), (100, .abundant),
    ]
    for (displayPercent, expected) in boundaries {
        assert(QuotaColorScale(displayPercent: displayPercent) == expected)
    }

    let rounded: [(Double, QuotaColorScale)] = [
        (5.49, .critical), (5.5, .low), (19.49, .low), (19.5, .amber),
        (39.49, .amber), (39.5, .abundant),
    ]
    for (percent, expected) in rounded {
        assert(QuotaColorScale(displayPercent: QuotaColorScale.displayPercent(percent)) == expected)
    }
    assert(QuotaColorScale.fillFraction(nil) == 0)
    assert(QuotaColorScale.fillFraction(0) == 0)
    assert(QuotaColorScale.fillFraction(0.2) == 0)
    assert(QuotaColorScale.fillFraction(0.5) == 0.005)
}

func checkDesktopOrbSelection(_ snapshot: DesktopCardSnapshot) {
    func presentation(_ card: DesktopCardSnapshot, _ target: DesktopOrbDisplayTarget = .auto,
                      pool: DesktopAntigravityPool = .gemini) -> DesktopOrbPresentation {
        .init(snapshot: card, target: target, sources: card.orbCandidates, antigravityPool: pool)
    }

    let cold = presentation(.empty)
    assert(cold.layout == .single && cold.layout.bodySize.width == 44 && cold.layout.bodySize.height == 44)
    assert(cold.lenses.count == 1 && cold.lenses[0].tooltip == "LimitArc · 暂无可用额度" && !cold.lenses[0].hasQuota)

    let both = presentation(snapshot)
    assert(both.layout == .spectacles && both.lenses.map { $0.candidate?.accountID } == ["working", "active"])
    assert(both.lenses[0].quota == .init(fiveHour: 100, weekly: 7))
    assert(both.lenses[1].candidate?.pool == .gemini && both.lenses[1].quota == .init(fiveHour: 82, weekly: 8))

    func account(gemini5h: Double?, geminiWeekly: Double?, claude5h: Double?, claudeWeekly: Double?,
                 current: Bool = true) -> AntigravityWidgetAccount {
        .init(id: "active", name: "A", providerIcon: nil, isCurrent: current,
              gemini5h: gemini5h, geminiWeekly: geminiWeekly, claude5h: claude5h, claudeWeekly: claudeWeekly)
    }

    var card = snapshot
    card.antigravityAccounts = [account(gemini5h: 100, geminiWeekly: 100, claude5h: 100, claudeWeekly: 13)]
    let right = presentation(card).lenses[1]
    assert(right.candidate?.pool == .gemini && right.quota == .init(fiveHour: 100, weekly: 100))
    for pool in DesktopAntigravityPool.allCases {
        let gauge = card.antigravityAccounts[0].reading(for: pool)
        let lens = presentation(card, pool: pool).lenses[1]
        assert(lens.candidate?.pool == gauge.pool && lens.quota == gauge.quota)
        if pool != .gemini { assert(lens.candidate?.pool == .claude && lens.quota.weekly == 13) }
    }
    assert(presentation(card, .antigravity).lenses == [right])
    assert(presentation(card, .codex).layout == .single && presentation(card, .codex).lenses == [both.lenses[0]])
    assert(presentation(card, .antigravity).layout == .single)

    card.isAPIRouteActive = true
    card.preferredCodexID = "working"
    let routed = presentation(card)
    assert(routed.layout == .spectacles && !routed.lenses[0].hasQuota && routed.lenses[1] == right)
    assert(routed.lenses[0].quota == .init(fiveHour: nil, weekly: nil))
    assert(routed.tooltip.hasPrefix("Codex · 外部 API\n"))
    assert(presentation(card, .codex).layout == .single && !presentation(card, .codex).lenses[0].hasQuota)
    assert(card.overviewCodexAccount?.id == "working", "The saved account is available in the desktop card")
    var apiOnly = card
    apiOnly.codexAccounts = []
    assert(presentation(apiOnly).layout == .single && presentation(apiOnly).lenses == [right])
    apiOnly.codexAccounts = [.init(id: "legacy", name: "随本地登录", providerIcon: nil, isCurrent: true,
                                   fiveHourPercent: 70, weeklyPercent: 1, isSavedOAuth: false)]
    assert(presentation(apiOnly).layout == .single && presentation(apiOnly).lenses == [right])
    apiOnly.isAPIRouteActive = false
    assert(presentation(apiOnly).layout == .single && presentation(apiOnly).lenses == [right])

    var signedOut = snapshot
    signedOut.codexAccounts.removeAll(where: \.isCurrent)
    let noCurrent = DesktopOrbPresentation(snapshot: signedOut, target: .auto, sources: snapshot.orbCandidates)
    assert(noCurrent.layout == .spectacles && !noCurrent.lenses[0].hasQuota)
    card.antigravityAccounts = [account(gemini5h: 30, geminiWeekly: 90, claude5h: 100, claudeWeekly: 13, current: false)]
    assert(presentation(card).layout == .spectacles && presentation(card).lenses.allSatisfy { !$0.hasQuota })
    assert(presentation(card, .antigravity).tooltip.contains("正在切换"))

    card.isAPIRouteActive = false
    card.codexAccounts.removeAll()
    card.antigravityAccounts = [account(gemini5h: 15, geminiWeekly: nil, claude5h: 100, claudeWeekly: 15)]
    let tied = presentation(card, pool: .auto)
    assert(tied.layout == .single && tied.lenses[0].candidate?.pool == .gemini)
    assert(tied.lenses[0].quota == .init(fiveHour: 15, weekly: nil))
    card.antigravityAccounts = [account(gemini5h: 100, geminiWeekly: 100, claude5h: nil, claudeWeekly: 0)]
    assert(presentation(card, pool: .auto).lenses[0].quota == .init(fiveHour: nil, weekly: 0))
    card.antigravityAccounts = [account(gemini5h: nil, geminiWeekly: nil, claude5h: nil, claudeWeekly: 31)]
    assert(!presentation(card).lenses[0].hasQuota)
    assert(presentation(card, pool: .auto).lenses[0].quota == .init(fiveHour: nil, weekly: 31))
    card.antigravityAccounts = [account(gemini5h: 52, geminiWeekly: nil, claude5h: nil, claudeWeekly: nil)]
    assert(presentation(card).lenses[0].candidate?.pool == .gemini)
    assert(presentation(card).lenses[0].quota == .init(fiveHour: 52, weekly: nil))
    assert(!presentation(card, pool: .claude).lenses[0].hasQuota)
    assert(presentation(card, pool: .auto).lenses[0].quota == .init(fiveHour: 52, weekly: nil))
    card.antigravityAccounts = [account(gemini5h: 75, geminiWeekly: 40, claude5h: 2, claudeWeekly: 90)]
    assert(presentation(card, pool: .auto).lenses[0].quota == .init(fiveHour: 2, weekly: 90))
    card.antigravityAccounts.removeAll()
    assert(presentation(card).layout == .single && !presentation(card).lenses[0].hasQuota)
}
