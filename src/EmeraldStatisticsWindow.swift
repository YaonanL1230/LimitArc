import AppKit
import SwiftUI

final class EmeraldStatisticsModel: ObservableObject {
    enum WeeklyView: Equatable {
        case today, weekdays, day(Int) // Monday is 0, matching the heatmap rows.
    }
    enum LongTermMetric: Int {
        case rate = 0, count = 1, availability = 2
    }
    @Published var weeklyView: WeeklyView = .today
    private(set) var reportDate: Date
    private var calendar: Calendar { EmeraldReport.calendar(localZone ? .current : EmeraldReport.defaultZone) }
    private var todayIndex: Int { (calendar.component(.weekday, from: reportDate) + 5) % 7 }
    private var displayedDay: Int {
        if case .day(let index) = weeklyView { return index }
        return todayIndex
    }
    var dailyHeading: String {
        let monday = EmeraldReport.weekStart(reportDate, calendar)
        let date = calendar.date(byAdding: .day, value: displayedDay, to: monday)!
        let prefix = displayedDay == todayIndex ? "今天 · " : ""
        let weekday = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"][displayedDay]
        return "\(prefix)\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日 \(weekday)"
    }
    var chartBins: [EmeraldBin]? {
        guard let report else { return nil }
        if longTerm { return report.cells }
        if weeklyView == .weekdays { return report.bars(hourly: false) }
        let start = displayedDay * 24
        return Array(report.cells[start..<(start + 24)])
    }
    @Published private(set) var report: EmeraldReport?
    @Published var longTerm = false { didSet { refresh() } }
    @Published var weeks: Int { didSet { preferences.set(weeks, forKey: "emeraldStatsWeeks"); refresh() } }
    @Published var metric: LongTermMetric { didSet { preferences.set(metric.rawValue, forKey: "emeraldStatsMetric") } }
    @Published var localZone: Bool { didSet {
        if case .day = weeklyView { weeklyView = .today }
        preferences.set(localZone, forKey: Self.localKey)
        refresh()
        zoneChanged()
    } }
    var automaticChecks: Bool {
        get { monitor.enabled }
        set {
            monitor.setEnabled(newValue)
            objectWillChange.send()
        }
    }
    var canCheckNow: Bool { monitor.snapshot().canCheck }
    func checkNow() {
        monitor.checkNow()
        objectWillChange.send()
    }
    static let localKey = "emeraldStatsLocalZone"
    private let monitor: EmeraldHealthMonitor
    private let preferences: UserDefaults
    private let zoneChanged: () -> Void

    init(monitor: EmeraldHealthMonitor, preferences: UserDefaults, zoneChanged: @escaping () -> Void) {
        self.monitor = monitor
        reportDate = monitor.observationTime
        self.preferences = preferences
        self.zoneChanged = zoneChanged
        self.localZone = preferences.bool(forKey: Self.localKey)
        if let savedMetric = preferences.object(forKey: "emeraldStatsMetric") as? Int,
           let parsed = LongTermMetric(rawValue: savedMetric) {
            self.metric = parsed
        } else {
            self.metric = preferences.bool(forKey: "emeraldStatsRaw") ? .count : .rate
        }
        self.weeks = preferences.object(forKey: "emeraldStatsWeeks") as? Int ?? 12
    }
    func refresh() {
        let now = monitor.observationTime
        if case .day = weeklyView, EmeraldReport.weekStart(now, calendar) != EmeraldReport.weekStart(reportDate, calendar) {
            weeklyView = .today
        }
        reportDate = now
        report = monitor.routeName.flatMap {
            monitor.history.report($0, at: now, weeks: longTerm ? weeks : 1,
                                   zone: localZone ? .current : EmeraldReport.defaultZone)
        }
    }
}

struct EmeraldStatisticsView: View {
    @ObservedObject var model: EmeraldStatisticsModel
    private var hourly: Bool { model.weeklyView != .weekdays }
    @State private var pinned: Int?
    @State private var hover: Int?
    private let days = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    private func label(_ index: Int) -> String {
        if model.longTerm { return String(format: "%@ %02d:00", days[index / 24], index % 24) }
        return hourly ? String(format: "%02d:00–%02d:00", index, index+1) : days[index]
    }
    private func availabilityText(_ value: Double) -> String {
        value >= 0.9995 ? "100%" : String(format: "%.1f%%", value * 100)
    }
    private func summaryTotals(_ bins: [EmeraldBin]) -> EmeraldBin {
        bins.reduce(into: EmeraldBin()) { $0.merge($1) }
    }
    private func detail(_ index: Int, _ bin: EmeraldBin) -> String {
        guard bin.observedSeconds > 0 || bin.totalChecks > 0 else { return "\(label(index)) · 无监测数据" }
        let availability = bin.availability.map { " · 可用率 \(availabilityText($0))" } ?? ""
        let counts = "成功 \(bin.successCount) 次 · 断连 \(bin.count) 次\(availability)"
        let weeks = " · \(bin.affectedWeeks.count)/\(bin.observedWeeks.count) 周出现"
        let durationPart: String
        if bin.recoveredCount > 0 {
            let duration = String(format: "约 %.1f 分钟", bin.totalDuration / Double(bin.recoveredCount) / 60)
            durationPart = " · 首发平均持续 \(duration)"
        } else if bin.count > 0 && bin.unknownStarts == 0 {
            durationPart = " · 延续自前序时段或未恢复"
        } else {
            durationPart = ""
        }
        let rate = model.longTerm && model.metric == .rate && bin.count > 0 ? String(format: " · %.1f 次/百小时", bin.rate) : ""
        let unknown = bin.unknownStarts > 0 ? " · 起点未知 \(bin.unknownStarts) 次" : ""
        return "\(label(index)) · \(counts)\(weeks)\(durationPart)\(rate)\(unknown)"
    }
    private func footer(_ bins: [EmeraldBin]?) -> String {
        guard let bins else { return "统计数据不可用" }
        if let index = hover ?? pinned, bins.indices.contains(index) { return detail(index, bins[index]) }
        let observed = bins.contains { $0.observedSeconds > 0 || $0.totalChecks > 0 }
        return observed ? "选择或指向时段以查看详情" : "暂无监测数据"
    }
    private func target<V: View>(_ content: V, index: Int, bin: EmeraldBin) -> some View {
        Button {
            if !model.longTerm && !hourly { model.weeklyView = .day(index) }
            else { pinned = index }
        } label: { content.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .onHover { inside in
                if inside { hover = index } else if hover == index { hover = nil }
            }
            .accessibilityLabel(detail(index, bin))
            .accessibilityHint(!model.longTerm && !hourly ? "查看当天按小时分布" : "")
    }
    private var options: some View {
        Menu {
            Toggle("每 5 分钟自动检测", isOn: $model.automaticChecks)
            Button("立即检测") { model.checkNow() }.disabled(!model.canCheckNow)
            Divider()
            Picker("长期范围", selection: $model.weeks) {
                Text("近 4 周").tag(4); Text("近 12 周").tag(12); Text("全部历史").tag(0)
            }
            Picker("长期指标", selection: $model.metric) {
                Text("每 100 监测小时").tag(EmeraldStatisticsModel.LongTermMetric.rate)
                Text("断连次数").tag(EmeraldStatisticsModel.LongTermMetric.count)
                Text("可用率").tag(EmeraldStatisticsModel.LongTermMetric.availability)
            }
            Picker("报告时区", selection: $model.localZone) {
                Text("UTC+8").tag(false); Text("本地 · \(TimeZone.current.identifier)").tag(true)
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("统计选项")
    }
    private func summaryLegend(_ bins: [EmeraldBin]?) -> some View {
        let totals = bins.map(summaryTotals) ?? EmeraldBin()
        return HStack(spacing: 10) {
            if totals.totalChecks > 0 {
                HStack(spacing: 4) {
                    if !model.longTerm {
                        Circle().fill(Color.green.opacity(0.8)).frame(width: 7, height: 7)
                    }
                    Text("成功 \(totals.successCount)")
                }
                HStack(spacing: 4) {
                    if !model.longTerm {
                        Circle().fill(Color.red.opacity(0.85)).frame(width: 7, height: 7)
                    }
                    Text("断连 \(totals.count)")
                }
                if let availability = totals.availability {
                    Text("· 可用率 \(availabilityText(availability))").foregroundStyle(.secondary)
                }
            } else {
                Text("暂无检测样本").foregroundStyle(.secondary)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.primary)
    }
    private func heatmap(_ bins: [EmeraldBin]) -> some View {
        let values: [Double] = bins.map { bin in
            switch model.metric {
            case .rate: return bin.rate
            case .count: return Double(bin.count)
            case .availability: return bin.availability.map { 1 - $0 } ?? 0
            }
        }
        let maximum = max(1e-9, values.max() ?? 0)
        let opacities = [0.30, 0.52, 0.76, 1.0]
        return VStack(spacing: 4) {
            HStack(spacing: 3) {
                Color.clear.frame(width: 30)
                ForEach(0..<24) { h in Text(h % 3 == 0 ? String(format:"%02d", h) : "").frame(maxWidth: .infinity) }
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            ForEach(0..<7) { day in
                HStack(spacing: 3) {
                    Text(days[day]).font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                    ForEach(0..<24) { hour in
                        let i = day * 24 + hour
                        let bin = bins[i]
                        let active = hover == i || pinned == i
                        let fill: Color = {
                            guard bin.observedSeconds > 0 || bin.totalChecks > 0 else { return Color.secondary.opacity(0.08) }
                            guard bin.count > 0 else { return Color.accentColor.opacity(0.12) }
                            let step = min(3, max(0, Int(floor(3.99 * values[i] / maximum))))
                            return Color.accentColor.opacity(opacities[step])
                        }()
                        target(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(fill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3)
                                        .stroke(active ? Color.primary.opacity(0.6) : Color.clear, lineWidth: 1.2)
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity),
                            index: i, bin: bin
                        )
                    }
                }
            }
        }
    }
    private func stackedBar(_ bin: EmeraldBin, maxHeight: CGFloat, peak: Int, active: Bool) -> some View {
        let total = bin.totalChecks
        let rawTotal = maxHeight * CGFloat(total) / CGFloat(peak)
        let totalHeight = bin.count > 0 ? max(4, rawTotal) : max(3, rawTotal)
        let redHeight: CGFloat
        let greenHeight: CGFloat
        if bin.count == 0 {
            redHeight = 0; greenHeight = totalHeight
        } else if bin.successCount == 0 {
            redHeight = totalHeight; greenHeight = 0
        } else {
            let rawRed = totalHeight * CGFloat(bin.count) / CGFloat(total)
            redHeight = min(totalHeight - 2, max(3, rawRed))
            greenHeight = max(2, totalHeight - redHeight)
        }
        return Group {
            if total == 0 {
                RoundedRectangle(cornerRadius: 2)
                    .fill(bin.observedSeconds > 0 ? Color.green.opacity(0.25) : Color.secondary.opacity(0.2))
                    .frame(height: 2)
            } else {
                VStack(spacing: 0) {
                    if greenHeight > 0 {
                        Rectangle().fill(Color.green.opacity(active ? 0.72 : 0.50)).frame(height: greenHeight)
                    }
                    if redHeight > 0 {
                        Rectangle().fill(Color.red.opacity(active ? 0.96 : 0.84)).frame(height: redHeight)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 2.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5)
                        .stroke(active ? Color.primary.opacity(0.55) : Color.clear, lineWidth: 1)
                )
            }
        }
    }
    private func bars(_ bins: [EmeraldBin]) -> some View {
        let peak = max(1, bins.map(\.totalChecks).max() ?? 0)
        return GeometryReader { geo in
            let maxBarHeight = max(8, geo.size.height - 40)
            HStack(alignment: .bottom, spacing: hourly ? 3 : 12) {
                ForEach(bins.indices, id: \.self) { i in
                    let bin = bins[i]
                    let active = hover == i || pinned == i
                    target(VStack(spacing: 4) {
                        Spacer(minLength: 0)
                        if bin.count > 0 {
                            Text("\(bin.count)")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(Color.red)
                        }
                        stackedBar(bin, maxHeight: maxBarHeight, peak: peak, active: active)
                        Text(hourly ? (i % 2 == 0 ? String(format:"%02d",i) : " ") : days[i])
                            .font(.caption).foregroundStyle(active ? .primary : .secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity), index: i, bin: bin)
                }
            }
        }
    }
    var body: some View {
        let bins = model.chartBins
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("视图", selection: $model.longTerm) { Text("本周").tag(false); Text("长期").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 150)
                Spacer()
                summaryLegend(bins)
                options
            }
            if !model.longTerm {
                HStack(spacing: 12) {
                    ForEach([true,false], id: \.self) { byHour in
                        Button(byHour ? "按小时" : "按星期") { model.weeklyView = byHour ? .today : .weekdays }.buttonStyle(.plain)
                            .foregroundStyle(hourly == byHour ? Color.primary : Color.secondary)
                            .fontWeight(hourly == byHour ? .semibold : .regular)
                    }
                    Spacer()
                    if hourly { Text(model.dailyHeading).foregroundStyle(.secondary) }
                }.font(.callout)
            }
            if let bins {
                if model.longTerm { heatmap(bins) } else { bars(bins) }
            } else { Spacer() }
            Text(footer(bins))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(height: 18, alignment: .leading)
        }
        .padding(20).frame(minWidth: 660, minHeight: 320)
        .onChange(of: model.longTerm) { hover = nil; pinned = nil }
        .onChange(of: model.weeklyView) { hover = nil; pinned = nil }
    }
}
