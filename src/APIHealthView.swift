import AppKit
import SwiftUI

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
                Circle()
                    .fill(Color(nsColor: snapshot.phase.panelTint))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(snapshot.phase.label).font(.callout)
            }
            if let request = latestRequest, let date = lastResultDate {
                TimelineView(.periodic(from: date, by: 60)) { context in
                    Text("最近请求 · \(request.resultLabel) · \(Self.relativeTime(since: date, now: context.date))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
