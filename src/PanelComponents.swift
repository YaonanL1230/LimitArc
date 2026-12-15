import AppKit
import SwiftUI

struct BankedResetCard: Decodable, Equatable {
    let resetType: String?
    let coveredLimits: [String]
    let expiresAt: Double?
    let expiryKnown: Bool

    func hasExpired(at now: Double) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }
}

struct BankedResetExpiry: Equatable {
    let timestamp: Double
    let daysLabel: String
    let badgeColor: NSColor

    init?(timestamp: Double?, now: Double) {
        guard let timestamp, timestamp.isFinite, timestamp > now else { return nil }
        let secondsPerDay = 86_400.0
        let remaining = timestamp - now
        self.timestamp = timestamp
        let days = Int(ceil(remaining / secondsPerDay))
        daysLabel = remaining < secondsPerDay ? "不足 1 天" : "\(days) 天"
        switch days {
        case ...7: badgeColor = PopoverStatusColor.critical
        case ...14: badgeColor = PopoverStatusColor.caution
        default: badgeColor = PopoverStatusColor.healthy
        }
    }
}

struct BankedResetSnapshot: Decodable {
    let accountID: String?
    let availableCount: Int?
    let lastFetchedAt: Double?
    let fetchStatus: String
    let cards: [BankedResetCard]?
    var pendingRedemption: Bool? = nil

    var hasCachedZeroAfterFailure: Bool {
        fetchStatus == "failed" && availableCount == 0 && lastFetchedAt != nil
    }

    func currentCount(at now: Double) -> Int? {
        guard fetchStatus == "success", let count = availableCount else { return nil }
        let known = cards ?? []
        let expired = known.filter { $0.hasExpired(at: now) }.count
        if expired == 0 { return count }
        return known.count == count ? count - expired : nil
    }

    func badgeTitle(at now: Double) -> String {
        if let count = currentCount(at: now), count > 0 || pendingRedemption != true {
            return String(count)
        }
        return hasCachedZeroAfterFailure && pendingRedemption != true ? "0" : "–"
    }

    func balanceLabel(at now: Double) -> String {
        if pendingRedemption == true { return "上次操作待核对" }
        if let count = currentCount(at: now) { return "\(count) 张可用" }
        if hasCachedZeroAfterFailure { return "0 张可用" }
        switch fetchStatus {
        case "success": return "待刷新"
        case "failed": return "读取失败"
        case "authRequired": return "需重新登录"
        default: return "可用数量未知"
        }
    }

    func nextExpiry(at now: Double) -> BankedResetExpiry? {
        guard pendingRedemption != true, (currentCount(at: now) ?? 0) > 0 else { return nil }
        let timestamp = (cards ?? []).compactMap(\.expiresAt).filter { $0 > now }.min()
        return BankedResetExpiry(timestamp: timestamp, now: now)
    }
}

struct BankedResetConfirmation: Decodable {
    let token: String
    let email: String
    let expiresAt: Double?
    let coveredLimits: [String]
    let retry: Bool
}

struct BankedResetOutcome: Decodable {
    let outcome: String
    let quota: QuotaSnapshot?
    let bankedReset: BankedResetSnapshot?
    let balanceRead: Bool
}

struct BankedResetDetails: View {
    let plan: String
    let snapshot: BankedResetSnapshot
    let openOfficialUsage: () -> Void
    var useReset: (() -> Void)? = nil
    let now = Date().timeIntervalSince1970

    static func timestamp(_ value: Double, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        QuotaDisplayTime.formatBankedTimestamp(Date(timeIntervalSince1970: value), timeZone: timeZone)
    }

    private var cards: [BankedResetCard] {
        (snapshot.cards ?? []).filter { !$0.hasExpired(at: now) }
    }

    private var titleHelp: String {
        var lines = ["上次成功读取：\(snapshot.lastFetchedAt.map { Self.timestamp($0) } ?? "暂无")"]
        if snapshot.hasCachedZeroAfterFailure {
            lines.append("最近读取失败，显示上次确认的数量")
        } else if snapshot.currentCount(at: now) == nil, let count = snapshot.availableCount {
            lines.append("上次确认：\(count) 张")
        }
        return lines.joined(separator: "\n")
    }

    static func coverage(_ coveredLimits: [String]) -> String {
        let names = [("5 hr", "5h"), ("Weekly", "每周"), ("Monthly", "每月")]
        let labels = names.filter { coveredLimits.contains($0.0) }.map(\.1)
        return labels.isEmpty ? "范围未知" : labels.joined(separator: " + ")
    }

    private func cardList(_ cards: [BankedResetCard]) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(cards.indices, id: \.self) { index in
                let card = cards[index]
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text(card.resetType == "Full reset" ? "完整重置" : "类型未知")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.coverage(card.coveredLimits)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Text(card.expiresAt.map { Self.timestamp($0) + " 到期" }
                             ?? (card.expiryKnown ? "无到期时间" : "到期时间未知"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let expiry = BankedResetExpiry(timestamp: card.expiresAt, now: now) {
                            Text(expiry.daysLabel)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    var body: some View {
        let cards = cards
        let count = snapshot.currentCount(at: now)
        let hasBalance = (count ?? 0) > 0
        let pending = snapshot.pendingRedemption == true
        let showEmptyBalance = !pending && (count == 0 || snapshot.hasCachedZeroAfterFailure)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("重置卡").font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(snapshot.balanceLabel(at: now))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .help(titleHelp)
            .accessibilityHint(titleHelp)
            if cards.count > 3 {
                ScrollView { cardList(cards) }
                    .frame(height: 164)
            } else if !cards.isEmpty {
                cardList(cards)
            } else if hasBalance {
                Text("卡片详情未知").foregroundStyle(.secondary)
            } else if showEmptyBalance {
                Text("暂无可用重置卡").foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if cards.contains(where: { !$0.coveredLimits.isEmpty }) {
                    let planName = plan.isEmpty ? "账户套餐" : "\(plan) 套餐"
                    let explanation = "列表中的覆盖额度根据\(planName)的官方规则推定，以官方用量页面为准。"
                    Text(plan.isEmpty ? "按套餐" : "按 \(planName)")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(explanation)
                        .accessibilityHint(explanation)
                }
                Button("官方查看", action: openOfficialUsage)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityHint("在浏览器中打开 Codex 用量设置")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                if let useReset = useReset, hasBalance || pending || showEmptyBalance {
                    Button(pending ? "核对" : "使用", action: useReset)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(showEmptyBalance)
                        .accessibilityLabel(pending ? "核对上次重置操作" : "使用重置卡")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

enum QuotaDisplayTime {
    private static let formatterLock = NSLock()
    private static var cachedFormatters: [String: DateFormatter] = [:]

    private static func makeFormatter(dateFormat: String, localeIdentifier: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = dateFormat
        return formatter
    }

    private static func format(_ date: Date, dateFormat: String, localeIdentifier: String, timeZone: TimeZone) -> String {
        if timeZone != .autoupdatingCurrent {
            return makeFormatter(dateFormat: dateFormat, localeIdentifier: localeIdentifier, timeZone: timeZone).string(from: date)
        }
        return formatterLock.withLock {
            let key = "\(localeIdentifier)|\(dateFormat)"
            let formatter = cachedFormatters[key] ?? {
                let created = makeFormatter(dateFormat: dateFormat, localeIdentifier: localeIdentifier, timeZone: .autoupdatingCurrent)
                cachedFormatters[key] = created
                return created
            }()
            return formatter.string(from: date)
        }
    }

    static func formatter(timeZone: TimeZone = .autoupdatingCurrent) -> DateFormatter {
        makeFormatter(dateFormat: "M'月'd'日' HH:mm", localeIdentifier: "zh_CN", timeZone: timeZone)
    }

    static func compactTimestamp(_ date: Date) -> String {
        format(date, dateFormat: "MM/dd HH:mm", localeIdentifier: "en_US_POSIX", timeZone: .autoupdatingCurrent)
    }

    static func compactDate(_ date: Date) -> String {
        format(date, dateFormat: "MM/dd", localeIdentifier: "en_US_POSIX", timeZone: .autoupdatingCurrent)
    }

    static func compactTime(_ date: Date) -> String {
        format(date, dateFormat: "HH:mm", localeIdentifier: "en_US_POSIX", timeZone: .autoupdatingCurrent)
    }

    static func formatBankedTimestamp(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        format(date, dateFormat: "M '月' d '日' HH:mm", localeIdentifier: "zh_CN", timeZone: timeZone)
    }

    static func updatedClockString(_ date: Date, calendar: Calendar = .current) -> String {
        let pattern = calendar.isDateInToday(date) ? "HH:mm" : "M'月'd'日' HH:mm"
        return format(date, dateFormat: pattern, localeIdentifier: "zh_CN", timeZone: .autoupdatingCurrent)
    }

    static func zoneLabel(_ zone: TimeZone = .autoupdatingCurrent) -> String {
        if zone.identifier == "Asia/Shanghai" { return "北京时间 · UTC+8" }
        return zone.localizedName(for: .generic, locale: Locale(identifier: "zh_CN")) ?? zone.identifier
    }

    static func compactRelativeResetText(until resetDate: Date, now: Date = Date()) -> String {
        let remaining = resetDate.timeIntervalSince(now)
        if remaining <= 0 { return "已到点" }
        let minutes = Int(remaining / 60)
        if minutes == 0 { return "<1m 后" }
        if minutes < 60 { return "\(minutes)m 后" }
        let h = minutes / 60
        let m = minutes % 60
        return m == 0 ? "\(h)h 后" : String(format: "%dh %02dm 后", h, m)
    }
}

enum PanelService: Int {
    case codex, antigravity
}

enum StatusItemIcon {
    case normal, low, critical

    init(lowestQuota: Double?) {
        guard let percent = lowestQuota, percent.isFinite else { self = .normal; return }
        if percent <= 5 { self = .critical }
        else if percent < 20 { self = .low }
        else { self = .normal }
    }

    func makeImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let appearance = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
            let dark = appearance == .darkAqua || appearance == .vibrantDark
            let stroke = dark ? NSColor.white : NSColor.black.withAlphaComponent(0.88)
            let (red, green, blue): (CGFloat, CGFloat, CGFloat)
            switch (self, dark) {
            case (.normal, true): (red, green, blue) = (48, 232, 168)
            case (.normal, false): (red, green, blue) = (0, 200, 133)
            case (.low, true): (red, green, blue) = (255, 159, 10)
            case (.low, false): (red, green, blue) = (255, 149, 0)
            case (.critical, true): (red, green, blue) = (255, 69, 58)
            case (.critical, false): (red, green, blue) = (255, 59, 48)
            }
            let dot = NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius: CGFloat = 7.25
            let diagonal: CGFloat = sqrt(0.5)
            let radiansPerDegree = CGFloat.pi / 180
            let gapCenter: CGFloat = 45
            let halfGap: CGFloat = 26

            context.saveGState()
            defer { context.restoreGState() }
            context.setStrokeColor(stroke.cgColor)
            context.setLineWidth(1.9)
            context.setLineCap(.round)
            context.addArc(center: center, radius: radius,
                           startAngle: (gapCenter + halfGap) * radiansPerDegree,
                           endAngle: (gapCenter - halfGap + 360) * radiansPerDegree, clockwise: false)
            context.strokePath()
            context.move(to: center)
            context.addLine(to: CGPoint(x: center.x + 3.4 * diagonal, y: center.y + 3.4 * diagonal))
            context.strokePath()
            context.setFillColor(dot.cgColor)
            context.fillEllipse(in: CGRect(x: center.x + radius * diagonal - 1.65,
                                           y: center.y + radius * diagonal - 1.65, width: 3.3, height: 3.3))
            return true
        }
        // Let the status button's current drawing appearance determine the colors on each draw.
        image.cacheMode = .never
        image.isTemplate = false
        return image
    }
}

enum AppBrand {
    static let name = "LimitArc"
    static let productDescription = "AI Quota Manager\nAI 额度管理器"

    static let icon: NSImage? = {
        guard let filename = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
              let url = Bundle.main.url(forResource: filename, withExtension: nil) else { return nil }
        return NSImage(contentsOf: url)
    }()

    static func alert() -> NSAlert {
        let alert = NSAlert()
        alert.icon = icon
        return alert
    }

    static func promptSingleLineText(title: String, informative: String, initialValue: String,
                                     placeholder: String?, accessibilityLabel: String) -> String? {
        let alert = alert()
        alert.messageText = title
        alert.informativeText = informative
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let input = NSTextField(string: initialValue)
        input.placeholderString = placeholder
        input.frame = NSRect(x: 0, y: 0, width: 300, height: 26)
        input.cell?.usesSingleLineMode = true
        input.setAccessibilityLabel(accessibilityLabel)
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    static func formAccessoryView(width: CGFloat = 340, rows: [(label: String, field: NSView, height: CGFloat)]) -> NSView {
        let labelHeight: CGFloat = 18
        let fieldGap: CGFloat = 4
        let rowGap: CGFloat = 10
        let totalHeight = rows.reduce(CGFloat(0)) { $0 + labelHeight + fieldGap + $1.height }
            + CGFloat(max(0, rows.count - 1)) * rowGap
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: totalHeight))
        var y = totalHeight
        for row in rows {
            y -= labelHeight
            let label = NSTextField(labelWithString: row.label)
            label.frame = NSRect(x: 0, y: y, width: width, height: labelHeight)
            y -= fieldGap + row.height
            row.field.frame = NSRect(x: 0, y: y, width: width, height: row.height)
            container.addSubview(label)
            container.addSubview(row.field)
            y -= rowGap
        }
        return container
    }
}

enum WakeModelMenuContent {
    @ViewBuilder
    static func codexModelItems(recommended: String?, options: [WakeModelOption], select: @escaping (String?) -> Void) -> some View {
        Button(recommended.map { "自动最轻（推荐 · \($0)）" } ?? "自动最轻（推荐）") { select(nil) }
        if !options.isEmpty {
            Divider()
            ForEach(options) { option in Button(option.label) { select(option.slug) } }
        }
    }

    @ViewBuilder
    static func codexEffortItems(efforts: [String], select: @escaping (String?) -> Void) -> some View {
        Button("最低（推荐 · \(efforts.first ?? "low")）") { select(nil) }
        Divider()
        ForEach(efforts, id: \.self) { effort in Button(effort) { select(effort) } }
    }

    @ViewBuilder
    static func antigravityPoolItems(recommended: String, options: [AntigravityWakeModelOption],
                                     select: @escaping (String?) -> Void, refresh: @escaping () -> Void) -> some View {
        Button("自动最轻（推荐 · \(recommended)）") { select(nil) }
        Divider()
        if options.isEmpty {
            Button("立即拉取模型列表…", action: refresh)
        } else {
            ForEach(options) { option in Button(option.slug) { select(option.slug) } }
        }
    }
}

extension APIHealthSnapshot.Phase {
    var panelTint: NSColor {
        switch self {
        case .verified: return PopoverStatusColor.healthy
        case .detecting: return PopoverStatusColor.caution
        case .failed: return PopoverStatusColor.critical
        case .unverified: return .secondaryLabelColor
        }
    }

    var label: String {
        switch self {
        case .verified: return "正常"
        case .failed: return "失败"
        case .detecting: return "检测中"
        case .unverified: return "未验证"
        }
    }
}

struct APIHealthDetails: View {
    let title: String
    let snapshot: APIHealthSnapshot
    let recheck: () -> Void

    var latestRequest: APIResponseObservation.Event? { snapshot.observation?.latest }
    var lastResultDate: Date? { latestRequest.map { Date(timeIntervalSince1970: $0.observedAt) } }

    static func relativeTime(since date: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        switch minutes {
        case 0: return "刚刚"
        case 1..<60: return "\(minutes) 分钟前"
        case 60..<1440: return "\(minutes / 60) 小时前"
        default: return "\(minutes / 1440) 天前"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(title).font(.headline).lineLimit(2)
                Spacer(minLength: 0)
                Button(action: recheck) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!snapshot.canCheck)
                .help("刷新记录")
                .accessibilityLabel("刷新记录")
            }
            HStack(spacing: 6) {
                Circle().fill(Color(nsColor: snapshot.phase.panelTint)).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(snapshot.phase.label).font(.callout)
            }
            if let request = latestRequest, let date = lastResultDate {
                TimelineView(.periodic(from: date, by: 60)) { context in
                    Text("最近请求 · \(request.resultLabel) · \(Self.relativeTime(since: date, now: context.date))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
