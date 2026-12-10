import CoreGraphics
import Foundation

@main
struct DesktopCardChecks {
    static func main() {
        checkQuotaColorScale()
        let snapshot = DesktopCardSnapshot(
            codexAccounts: [
                .init(id: "saved-first", name: "工作", providerIcon: "outlook", isCurrent: false,
                      fiveHourPercent: 75, weeklyPercent: 1, isSavedOAuth: true),
                .init(id: "working", name: "个人", providerIcon: "gmail", isCurrent: true,
                      fiveHourPercent: 100, weeklyPercent: 7, isSavedOAuth: true),
            ],
            isAPIRouteActive: false,
            monitoredRoute: .init(title: "Test gateway", connected: true, statusText: "已连通", checkedTimeText: "19:25"),
            antigravityAccounts: [
                .init(id: "active", name: "当前 CLI", providerIcon: nil, isCurrent: true,
                      gemini5h: 82, geminiWeekly: 8, claude5h: 100, claudeWeekly: 13),
            ],
            wakeSummaryText: "唤醒 2/2"
        )

        assert(snapshot.codexAccounts.map(\.id) == ["saved-first", "working"])
        let firstPage = DesktopCardLayout.mediumPages(for: snapshot, windowWidth: 480)[0]
        assert(firstPage.antigravityPools.map(\.id) == ["gemini", "claude"])
        assert(firstPage.antigravityPools[0].quota == .init(fiveHour: 82, weekly: 8))
        assert(firstPage.antigravityPools[1].quota == .init(fiveHour: 100, weekly: 13))
        assert(!firstPage.usesSharedFooter)
        checkDesktopOrbSelection(snapshot)
        assert(snapshot.overviewCodexAccount?.id == "working")
        var apiRoute = snapshot
        apiRoute.isAPIRouteActive = true
        apiRoute.monitoredRoute = nil
        assert(apiRoute.overviewCodexAccount?.id == "saved-first")
        apiRoute.preferredCodexID = "working"
        assert(apiRoute.overviewCodexAccount?.id == "working")

        assert(DesktopCardQuota(fiveHour: 100, weekly: 7).lowest == 7)
        assert(DesktopCardQuota(fiveHour: 1, weekly: 75).lowest == 1)
        assert(DesktopCardQuota(fiveHour: 100, weekly: 100).lowest == 100)
        assert(DesktopCardQuota(fiveHour: nil, weekly: 0).lowest == 0)
        assert(DesktopCardQuota(fiveHour: nil, weekly: nil).lowest == nil)
        assert(DesktopCardQuota.arcFraction(nil) == 0)
        assert(DesktopCardQuota.arcFraction(-1) == 0.0)
        assert(DesktopCardQuota.arcFraction(0) == 0.0)
        assert(DesktopCardQuota.text(0.2) == "0" && DesktopCardQuota.arcFraction(0.2) == 0.0)
        assert(DesktopCardQuota.text(0.5) == "1" && DesktopCardQuota.arcFraction(0.5) == 0.04)
        assert(DesktopCardQuota.arcFraction(1) == 0.04)
        assert(DesktopCardQuota.arcFraction(5) == 0.05)
        assert(DesktopCardQuota.arcFraction(120) == 1)

        var update = snapshot
        assert(update == snapshot)
        update.codexAccounts.reverse()
        assert(update != snapshot)
        update = snapshot
        update.wakeSummaryText = "唤醒 1/2"
        assert(update != snapshot)

        for codexCount in 0...8 {
            for hasAgy in [false, true] {
                var layout = DesktopCardSnapshot.empty
                layout.codexAccounts = (0..<codexCount).map { index in
                    CodexWidgetAccount(id: "c\(index)", name: "c\(index)", providerIcon: nil,
                                       isCurrent: index == codexCount - 1, fiveHourPercent: nil, weeklyPercent: nil)
                }
                if hasAgy {
                    layout.antigravityAccounts = [
                        AntigravityWidgetAccount(id: "current", name: "当前 CLI", providerIcon: nil,
                                                 isCurrent: true, gemini5h: 80, geminiWeekly: 70,
                                                 claude5h: 60, claudeWeekly: 50),
                    ]
                }
                let pages = DesktopCardLayout.mediumPages(for: layout, windowWidth: 480)
                assert(pages.allSatisfy { $0.codex.count + $0.antigravityPools.count <= 4 })
                assert(pages.flatMap(\.codex).map(\.id).sorted() == layout.codexAccounts.map(\.id))
                assert(pages.flatMap(\.antigravityPools).map(\.id) == (hasAgy ? ["gemini", "claude"] : []))
                assert(pages[0].codex.contains(where: \.isCurrent) == (codexCount > 0))
                assert(pages[0].isEmpty == (codexCount == 0 && !hasAgy))
                if codexCount == 1 && hasAgy {
                    assert(pages.count == 1 && pages[0].usesSharedFooter)
                }
                if codexCount == 2 && hasAgy {
                    assert(pages.count == 1 && !pages[0].usesSharedFooter)
                }
                let small = DesktopCardLayout.smallPage(for: layout)
                assert(small.codex.count == min(codexCount, 1) && small.antigravity.count == (hasAgy ? 1 : 0))
            }
        }
        assert(DesktopCardLayout.mediumPages(for: snapshot, windowWidth: 370).allSatisfy {
            $0.codex.count + $0.antigravityPools.count <= 3
        })
        assert(DesktopCardQuota.text(nil) == "–")

        for tab in DesktopCardTab.allCases { assert(DesktopCardTab(url: tab.url) == tab) }
        assert(DesktopCardTab(url: URL(string: "limitarc://open?tab=unknown")!) == nil)
        assert(DesktopCardTab(url: URL(string: "https://open?tab=codex")!) == nil)
        assert(DesktopCardTab(url: URL(string: "limitarc://other?tab=codex")!) == nil)

        let screen = CGRect(x: -1200, y: 45, width: 1200, height: 800)
        for width in [240.0, 480.0] {
            for left in [true, false] {
                for bottom in [true, false] {
                    let orb = CGRect(x: left ? screen.minX : screen.maxX - 40,
                                     y: bottom ? screen.minY : screen.maxY - 40, width: 40, height: 40)
                    let card = DesktopOrbPlacement.expandedFrame(orb: orb, size: CGSize(width: width, height: 212), in: screen)
                    assert(screen.contains(card))
                    assert(card.width == width && card.height == 212)
                    assert(left ? card.minX == screen.minX : card.maxX == screen.maxX)
                    assert(bottom ? card.minY == orb.maxY + 6 : card.maxY == orb.minY - 6)
                }
            }
        }
        let centered = CGRect(x: screen.midX - 49, y: 600, width: 98, height: 44)
        let centeredCard = DesktopOrbPlacement.expandedFrame(orb: centered, size: CGSize(width: 480, height: 212), in: screen)
        assert(centeredCard.midX == centered.midX && centeredCard.maxY == centered.minY - 6)
        let narrow = CGRect(x: 40, y: -300, width: 320, height: 150)
        let clamped = DesktopOrbPlacement.clamped(CGRect(x: -100, y: -900, width: 40, height: 40), to: narrow)
        assert(clamped.origin == narrow.origin)
        assert(DesktopOrbPlacement.expandedFrame(orb: clamped, size: CGSize(width: 480, height: 212), in: narrow) == narrow)

        // Verify WidgetSnapshotStore stat-cache skips redundant publishes and invalidates on external overwrites/deletes.
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("limitarc-widget-cache-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let storeURL = storeDir.appendingPathComponent("widget-snapshot.json")
        let store = WidgetSnapshotStore(fileURL: storeURL)
        assert(store.read() == nil)
        var reloads = 0
        var firstSnap = snapshot
        firstSnap.updatedAt = Date(timeIntervalSince1970: 1_760_000_000)
        assert(try! store.publish(firstSnap) { reloads += 1 })
        assert(reloads == 1)
        assert(store.read() == firstSnap)
        var sameContent = firstSnap
        sameContent.updatedAt = Date(timeIntervalSince1970: 1_760_000_060)
        assert(!(try! store.publish(sameContent) { reloads += 1 }))
        assert(reloads == 1)
        var externalSnap = firstSnap
        externalSnap.wakeSummaryText = "唤醒 0/2"
        try! JSONEncoder().encode(externalSnap).write(to: storeURL, options: .atomic)
        assert(store.read()?.wakeSummaryText == "唤醒 0/2")
        try! FileManager.default.removeItem(at: storeURL)
        assert(store.read() == nil)

        print("Desktop card data and orb placement checks passed")
    }
}
