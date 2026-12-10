import AppKit
import SwiftUI

enum PopoverLayout {
    static let margin: CGFloat = 18
    static let rowInset: CGFloat = 10
    static let sectionSpacing: CGFloat = 12
    static let overviewDividerSpacing: CGFloat = 7.5
}

struct PopoverView: View {
    @ObservedObject var model: PopoverViewModel
    let showMoreMenu: (NSView) -> Void
    let contentHeightChanged: (CGFloat) -> Void
    private static let columns = 3
    private static let tileSpacing: CGFloat = 8

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Group {
                    if model.selection.page == .main {
                        tileGrid.padding(.top, 12).padding(.bottom, 10)
                    } else {
                        backBar.frame(height: 32).padding(.top, 10).padding(.bottom, 8)
                    }
                }
                .padding(.horizontal, PopoverLayout.margin)
                PopoverSeparator()
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
            .measurePopoverHeight()

            if model.selection.page == .main {
                ServiceDetailsView(model: model)
                    .id(model.selection.tile)
                PopoverActionBar(model: model, showMoreMenu: showMoreMenu)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .measurePopoverHeight()
            } else {
                PopoverContentScroll {
                    PopoverSubviews(model: model)
                }
                .id(model.selection.page)
            }
        }
        .frame(width: model.width)
        .environment(\.popoverPalette, model.palette)
        .onPreferenceChange(PopoverContentHeight.self) { height in
            if height > 0 { contentHeightChanged(height) }
        }
    }

    private var tileGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: Self.tileSpacing), count: Self.columns)
        return LazyVGrid(columns: columns, spacing: Self.tileSpacing) {
            ForEach(PopoverTile.allCases) { tile in
                let selected = tile == model.selection.tile
                let quota = model.data.lowestQuota(for: tile, now: model.now)
                Button { model.select(tile) } label: {
                    VStack(spacing: 4) {
                        PopoverBrandIcon(brand: tile.brand, size: 18, fallback: "square.grid.2x2")
                        Text(tile.title)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(PopoverButtonStyle(selected: selected, tile: true))
                .accessibilityIdentifier("tile-\(tile.rawValue)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(tile == .overview ? "" : "最低剩余额度 \(quota.percentText)")
                .help("\(tile.title) · ⌘\(tile.rawValue)")
            }
        }
    }

    private var backBar: some View {
        HStack(spacing: 6) {
            Button { model.open(.main) } label: {
                Label("返回", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 27)
            }
            .buttonStyle(PopoverButtonStyle())
            .accessibilityIdentifier("popover-back")
            Text(model.selection.page.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

}

private struct PopoverActionBar: View {
    @ObservedObject var model: PopoverViewModel
    let showMoreMenu: (NSView) -> Void
    @State private var menuAnchor = NSView()

    var body: some View {
        let data = model.data
        let tile = model.selection.tile
        let feedback = data.switchFeedback(for: tile)
        let status = feedback ?? data.updateText(for: tile, now: model.now)
        let statusHelp = [feedback, data.updatedAt(for: tile).map(QuotaDisplayTime.compactTimestamp), data.readError(for: tile)]
            .compactMap { $0 }.joined(separator: "\n")
        VStack(spacing: 0) {
            PopoverSeparator()
            HStack(spacing: 8) {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(statusHelp.isEmpty ? status : statusHelp)
                    .accessibilityIdentifier("popover-updated-time")

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button(action: model.refresh) {
                        Group {
                            if data.isRefreshing(tile) {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                        }
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PopoverRowHoverStyle())
                    .disabled(!data.canRefresh(tile))
                    .accessibilityLabel("手动刷新")
                    .accessibilityIdentifier("popover-refresh")
                    .accessibilityValue(data.isRefreshing(tile) ? "刷新中" : "")
                    .help("手动刷新额度 · ⌘R")

                    Button { showMoreMenu(menuAnchor) } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 26, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PopoverRowHoverStyle())
                    .background { PopoverMenuAnchor(view: menuAnchor).allowsHitTesting(false) }
                    .accessibilityLabel("设置与更多")
                    .accessibilityIdentifier("popover-more")
                    .help("设置与更多 · ⌘,")
                }
            }
            .padding(.horizontal, PopoverLayout.margin)
            .padding(.vertical, 11)
        }
    }
}

private struct PopoverMenuAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView {
        view.identifier = NSUserInterfaceItemIdentifier("popover-more-anchor")
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct PopoverContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

extension View {
    func measurePopoverHeight() -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: PopoverContentHeight.self, value: geometry.size.height)
            }
        }
    }
}

struct PopoverContentScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .measurePopoverHeight()
        }
    }
}

struct PopoverSeparator: View {
    var body: some View {
        Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.75)).frame(height: 0.5)
            .padding(.horizontal, PopoverLayout.margin).accessibilityHidden(true)
    }
}

struct PopoverOverviewDivider: View {
    var body: some View {
        Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.45))
            .frame(height: 0.5).accessibilityHidden(true)
    }
}

struct PopoverMeter: View {
    let reading: PopoverQuotaReading
    var minimumFillWidth: CGFloat = 0

    var body: some View {
        let fraction = reading.fraction
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(nsColor: .quaternaryLabelColor))
                if fraction > 0 {
                    let width = min(geometry.size.width, max(minimumFillWidth, geometry.size.width * fraction))
                    Capsule().fill(reading.colorScale.linearGradient(for: reading.window)).frame(width: width)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct PopoverButtonStyle: ButtonStyle {
    var selected = false
    var tile = false

    func makeBody(configuration: Configuration) -> some View {
        Highlight(configuration: configuration, selected: selected, tile: tile)
    }

    private struct Highlight: View {
        let configuration: Configuration
        let selected: Bool
        let tile: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.popoverPalette) private var palette
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        var body: some View {
            let emphasized = selected || (enabled && !tile && (hovered || configuration.isPressed))
            let accent = Color(nsColor: palette.accent)
            let foreground = emphasized ? accent : Color(nsColor: .labelColor)
            let secondary = emphasized ? accent : Color(nsColor: .secondaryLabelColor)
            configuration.label
                .contentShape(Rectangle())
                .foregroundStyle(foreground, secondary)
                .background {
                    if emphasized {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(accent.opacity(0.12))
                            .overlay {
                                if selected {
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(accent.opacity(contrast == .increased ? 1 : 0.45))
                                }
                            }
                    } else if hovered && enabled {
                        RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .quaternaryLabelColor))
                    }
                }
                .opacity(enabled ? 1 : 0.52)
                .onHover { hovered = $0 }
        }
    }
}

struct PopoverRowHoverStyle: ButtonStyle {
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        Highlight(configuration: configuration, cornerRadius: cornerRadius)
    }

    private struct Highlight: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.primary.opacity(enabled && (hovered || configuration.isPressed) ? 0.05 : 0))
                }
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.55)
                .onHover { hovered = $0 }
        }
    }
}

struct PopoverMenuRow: View {
    let title: String
    var trailing: String?
    var arrow: Bool
    var busy: Bool
    var identifier: String
    var action: () -> Void

    init(_ title: String, trailing: String? = nil, arrow: Bool = false, busy: Bool = false,
         identifier: String = "", action: @escaping () -> Void) {
        self.title = title
        self.trailing = trailing
        self.arrow = arrow
        self.busy = busy
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                if busy {
                    ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                }
                if let trailing { Text(trailing).font(.system(size: 11)).foregroundStyle(.secondary) }
                if arrow {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, PopoverLayout.rowInset)
            .frame(height: 30)
        }
        .buttonStyle(PopoverButtonStyle())
        .padding(.horizontal, -PopoverLayout.rowInset)
        .accessibilityIdentifier(identifier)
    }
}
