import AppKit
import SwiftUI

struct ServiceDetailsView: View {
    @ObservedObject var model: PopoverViewModel

    private var data: PopoverData { model.data }
    private var tile: PopoverTile { model.selection.tile }

    var body: some View {
        if model.compactHeight {
            PopoverContentScroll {
                VStack(spacing: 0) {
                    header
                    details
                    statusFooter
                }
            }
        } else {
            VStack(spacing: 0) {
                fixedSection(header)
                PopoverContentScroll { details }
                fixedSection(statusFooter)
            }
        }
    }

    private func fixedSection<Section: View>(_ section: Section) -> some View {
        section.fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            .measurePopoverHeight()
    }

    private var details: some View {
        PopoverAccountDetails(model: model)
            .padding(.horizontal, PopoverLayout.margin)
            .padding(.top, tile == .overview ? 8 : 0)
            .padding(.bottom, data.wakeTimes.isEmpty ? PopoverLayout.sectionSpacing : 0)
    }

    @ViewBuilder private var header: some View {
        if tile != .overview {
            let choices = data.quickSwitchChoices(for: tile)
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 4) {
                    Text(tile.title).font(.system(size: 15, weight: .semibold)).fixedSize()
                        .accessibilityAddTraits(.isHeader)
                    if let incident = data.providerStatus(for: tile), incident.hasIssue {
                        Button { NSWorkspace.shared.open(incident.statusURL) } label: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color(nsColor: incident.severity == .critical || incident.severity == .major
                                                       ? PopoverStatusColor.critical : PopoverStatusColor.caution))
                        }
                        .buttonStyle(.plain)
                        .help("\(incident.severity.shortLabel)：\(incident.summary)\n点击打开官方状态页")
                        .accessibilityLabel("\(tile.title) \(incident.severity.shortLabel)")
                    }
                }
                if choices.isEmpty {
                    Spacer(minLength: 0)
                    if tile == .antigravity, data.canEnrollAntigravity {
                        Button { model.onAction(.enrollCurrentAntigravity) } label: {
                            Label("收录账号", systemImage: "plus")
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9)
                                .frame(height: 22)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("将当前 Antigravity 登录收录到 LimitArc，方便多账号切换")
                        .accessibilityIdentifier("antigravity-header-enroll")
                    }
                } else {
                    PopoverQuickSwitch(choices: choices, onSelect: model.onAction)
                        .disabled(tile == .antigravity ? !data.canSwitchAntigravity : !data.canSwitchCodex)
                }
            }
            .padding(.horizontal, PopoverLayout.margin)
            .padding(.vertical, PopoverLayout.sectionSpacing)
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        if !data.wakeTimes.isEmpty {
            if tile == .overview {
                PopoverOverviewDivider()
                    .padding(.horizontal, PopoverLayout.margin)
                    .padding(.vertical, PopoverLayout.overviewDividerSpacing)
            }
            wakeSummary
                .padding(.horizontal, PopoverLayout.margin - PopoverLayout.rowInset)
                .padding(.top, tile == .overview ? 0 : PopoverLayout.sectionSpacing)
                .padding(.bottom, 8)
        }
    }

    private var wakeSummary: some View {
        let services = tile.wakeService.map { [$0] } ?? [.codex, .antigravity]
        var text: AttributedString
        if let service = tile.wakeService {
            text = AttributedString(data.today(service)?.text ?? "今日唤醒")
            for time in data.wakeTimes {
                let period = data.period(time, for: service)
                let mark: String
                switch period.state {
                case "succeeded": mark = "✓"
                case "disabled", "skipped": mark = "–"
                case "running": mark = "…"
                case "pending", "waiting", "notDue", "not_due", "off": mark = ""
                default: mark = "!"
                }
                text.append(AttributedString(" · "))
                var marker = AttributedString(mark.isEmpty ? period.time : "\(period.time) \(mark)")
                if mark == "!" { marker.foregroundColor = Color(nsColor: PopoverStatusColor.caution) }
                text.append(marker)
            }
        } else {
            let codex = data.today(.codex)?.text.replacingOccurrences(of: "今日完成 ", with: "") ?? "–"
            let agy = data.today(.antigravity)?.text.replacingOccurrences(of: "今日完成 ", with: "") ?? "–"
            text = AttributedString("今日唤醒 · Codex \(codex) · Antigravity \(agy)")
        }
        let help = ([data.wakeZoneLabel, data.snapshot.target] + services.compactMap { data.today($0)?.details }
                    + [data.snapshot.powerMessage]).filter { !$0.isEmpty }.joined(separator: "\n")
        return Button { model.open(.wakeSettings) } label: {
            HStack(spacing: 6) {
                Label { Text(text) } icon: { Image(systemName: "clock") }
                    .font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                    .padding(.leading, 4).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(minHeight: 16)
            .padding(.horizontal, PopoverLayout.rowInset)
            .padding(.vertical, 7)
        }
        .buttonStyle(PopoverRowHoverStyle())
        .help(help)
        .accessibilityHint("打开定时与自动唤醒设置")
        .accessibilityIdentifier("popover-wake-summary")
    }
}

private struct PopoverQuickSwitch: View {
    let choices: [PopoverSwitchChoice]
    let onSelect: (PopoverAction) -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.popoverPalette) private var palette

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(choices) { choice in
                        pill(choice)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(1)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .frame(minWidth: geometry.size.width, alignment: .trailing)
            }
            .clipShape(Capsule())
        }
        .frame(height: 24)
        .accessibilityIdentifier("popover-quick-switch")
    }

    private func pill(_ choice: PopoverSwitchChoice) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let accent = Color(nsColor: palette.accent)
        return Button { onSelect(choice.action) } label: {
            HStack(spacing: 4) {
                Text(choice.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: 104)
                if let health = choice.health { PopoverHealthDot(phase: health) }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .frame(minWidth: 30)
            .frame(height: 22)
            .background {
                if choice.current {
                    shape.fill(accent.opacity(0.12))
                        .overlay {
                            shape.strokeBorder(accent.opacity(0.48), lineWidth: 1)
                        }
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .opacity(enabled || choice.current ? 1 : 0.6)
        .accessibilityIdentifier(choice.id)
        .accessibilityValue(choice.health?.label ?? "")
        .accessibilityAddTraits(choice.current ? .isSelected : [])
        .popoverEmailHelp(choice.help, containsEmail: choice.helpContainsEmail)
    }
}

struct PopoverHealthDot: View {
    let phase: APIHealthSnapshot.Phase

    var body: some View {
        Circle().fill(Color(nsColor: phase.panelTint)).frame(width: 5.5, height: 5.5)
            .accessibilityHidden(true)
    }
}
