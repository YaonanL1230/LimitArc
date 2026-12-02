import CoreGraphics
import SwiftUI

enum QuotaRingStyle {
    static let track = Color.primary.opacity(0.11)

    static func accessibilityValue(_ quota: DesktopCardQuota) -> String {
        let fiveHour = QuotaColorScale.displayPercent(quota.fiveHour).map { "\($0)%" } ?? "未知"
        let weekly = QuotaColorScale.displayPercent(quota.weekly).map { "\($0)%" } ?? "未知"
        return "5 小时 \(fiveHour)，每周 \(weekly)"
    }
}

struct QuotaArc: Shape {
    let radius: CGFloat
    let sweep: Double

    func path(in rect: CGRect) -> Path {
        guard sweep > 0 else { return Path() }
        var path = Path()
        path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: radius,
                    startAngle: .zero, endAngle: .degrees(sweep),
                    clockwise: false)
        return path
    }
}

enum ConcentricSemiGaugeSize {
    case small, medium

    var diameter: CGFloat { self == .small ? 100 : DesktopCardLayout.mediumGaugeWidth }
    var stroke: CGFloat { self == .small ? 10.5 : 11 }
    var centerY: CGFloat { diameter / 2 }
    var outerRadius: CGFloat { centerY - stroke / 2 }
    var innerRadius: CGFloat { outerRadius - stroke - 2.5 }
    var hollowDiameter: CGFloat { (innerRadius - stroke / 2) * 2 }
    var height: CGFloat { centerY + outerRadius * CoreGraphics.sin(5 * CGFloat.pi / 180) + stroke / 2 }
}

struct ConcentricSemiGauge<Center: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let quota: DesktopCardQuota
    let size: ConcentricSemiGaugeSize
    @ViewBuilder let center: () -> Center

    private func ring(_ percent: Double?, radius: CGFloat, window: QuotaColorScale.Window) -> some View {
        let stroke = StrokeStyle(lineWidth: size.stroke, lineCap: .round)
        let sweep = 190 * DesktopCardQuota.arcFraction(percent)
        let progress = QuotaArc(radius: radius, sweep: sweep)
        let rotation = Angle.degrees(175)
        let displayPercent = QuotaColorScale.displayPercent(percent)
        let scale = QuotaColorScale(displayPercent: displayPercent)
        let label = Text(displayPercent.map { "\($0)%" } ?? "–")
            .font(.system(size: 9, weight: .bold))
            .monospacedDigit()
            .fixedSize()
        let top = CGPoint(x: size.diameter / 2, y: size.centerY - radius)

        return ZStack {
            QuotaArc(radius: radius, sweep: 190).stroke(QuotaRingStyle.track, style: stroke)
                .rotationEffect(rotation)
            if sweep > 0 {
                progress.stroke(scale.angularGradient(for: window, sweep: sweep), style: stroke)
                    .rotationEffect(rotation)
            }
            label.foregroundStyle(scale.labelColor(in: colorScheme, normal: .primary.opacity(0.78)))
                .position(top)
            if sweep > 0 {
                label.foregroundStyle(.white)
                    .position(top)
                    .mask { progress.stroke(style: stroke).rotationEffect(rotation) }
            }
        }
        .frame(width: size.diameter, height: size.diameter)
        .position(x: size.diameter / 2, y: size.centerY)
        .accessibilityHidden(true)
    }

    var body: some View {
        ZStack {
            ring(quota.fiveHour, radius: size.outerRadius, window: .fiveHour)
            ring(quota.weekly, radius: size.innerRadius, window: .weekly)
            center()
                .frame(maxWidth: size.hollowDiameter - 6)
                .position(x: size.diameter / 2, y: size.centerY - 2)
        }
        .frame(width: size.diameter, height: size.height)
        .accessibilityElement(children: .combine)
        .accessibilityValue(QuotaRingStyle.accessibilityValue(quota))
    }
}

struct ConcentricOrbGauge: View {
    @Environment(\.colorScheme) private var colorScheme
    let quota: DesktopCardQuota

    static func isFullRing(_ percent: Double?) -> Bool {
        guard let percent, percent.isFinite else { return false }
        return percent >= 94
    }

    var body: some View {
        let displayPercent = QuotaColorScale.displayPercent(quota.lowest)
        let percent = displayPercent.map { "\($0)%" } ?? "–"
        ZStack {
            ring(quota.fiveHour, diameter: 34, width: 2.5, window: .fiveHour)
            ring(quota.weekly, diameter: 26, width: 2, window: .weekly)
            Text(percent)
                .font(.system(size: percent.count > 3 ? 7 : 9, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(QuotaColorScale(displayPercent: displayPercent).labelColor(in: colorScheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("LimitArc")
        .accessibilityValue(QuotaRingStyle.accessibilityValue(quota))
    }

    private func ring(_ percent: Double?, diameter: CGFloat, width: CGFloat, window: QuotaColorScale.Window) -> some View {
        let radius = (diameter - width) / 2
        let stroke = StrokeStyle(lineWidth: width, lineCap: .round)
        let sweep = 360 * DesktopCardQuota.arcFraction(percent)
        let scale = QuotaColorScale(displayPercent: QuotaColorScale.displayPercent(percent))
        return ZStack {
            Circle().strokeBorder(QuotaRingStyle.track, lineWidth: width)
            if Self.isFullRing(percent) {
                Circle().strokeBorder(scale.fullRingGradient(for: window), lineWidth: width)
            } else if sweep > 0 {
                QuotaArc(radius: radius, sweep: sweep)
                    .stroke(scale.angularGradient(for: window, sweep: sweep), style: stroke)
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: diameter, height: diameter)
    }
}
