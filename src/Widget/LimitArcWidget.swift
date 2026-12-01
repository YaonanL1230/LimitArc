import SwiftUI
import WidgetKit

@main
struct LimitArcWidgetBundle: WidgetBundle {
    var body: some Widget { LimitArcWidget() }
}

private struct QuotaEntry: TimelineEntry {
    let date: Date
    let snapshot: LimitArcWidgetSnapshot
}

private struct QuotaProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry {
        QuotaEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        let snapshot = context.isPreview ? .sample : WidgetSnapshotStore.shared?.read() ?? .empty
        completion(QuotaEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        let entry = QuotaEntry(date: Date(), snapshot: WidgetSnapshotStore.shared?.read() ?? .empty)
        completion(Timeline(entries: [entry], policy: .never))
    }
}

private struct LimitArcWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LimitArcWidget", provider: QuotaProvider()) { entry in
            WidgetCard(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("LimitArc")
        .description("查看 Codex 和 Antigravity 的 5 小时与每周余量。")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

private struct WidgetCard: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: LimitArcWidgetSnapshot

    var body: some View {
        DesktopQuotaCard(isMedium: family == .systemMedium, snapshot: snapshot, open: nil)
            .widgetURL(family == .systemSmall ? DesktopCardTab.overview.url : nil)
    }
}

extension LimitArcWidgetSnapshot {
    static let sample = Self(
        updatedAt: Calendar.current.date(bySettingHour: 19, minute: 25, second: 0, of: Date()) ?? Date(),
        codexAccounts: [
            .init(id: "personal", name: "小林", providerIcon: "gmail", isCurrent: true,
                  fiveHourPercent: 100, weeklyPercent: 7),
            .init(id: "work", name: "工作", providerIcon: "outlook", isCurrent: false,
                  fiveHourPercent: 75, weeklyPercent: 1),
        ],
        isAPIRouteActive: false,
        monitoredRoute: .init(title: "Emerald", connected: true, statusText: "已连通", checkedTimeText: "19:25"),
        antigravityAccounts: [
            .init(id: "current", name: "当前 CLI", providerIcon: nil, isCurrent: true,
                  gemini5h: 100, geminiWeekly: 8, claude5h: 100, claudeWeekly: 13),
        ],
        wakeSummaryText: "唤醒 2/2"
    )
}
