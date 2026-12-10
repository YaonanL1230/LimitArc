import SwiftUI

enum QuotaColorScale {
    case missing, abundant, amber, low, critical

    enum Window { case fiveHour, weekly }

    init(displayPercent: Int?) {
        switch displayPercent {
        case nil: self = .missing
        case let value? where value <= 5: self = .critical
        case let value? where value < 20: self = .low
        case let value? where value < 40: self = .amber
        default: self = .abundant
        }
    }

    static func displayPercent(_ percent: Double?) -> Int? {
        guard let percent, percent.isFinite else { return nil }
        return Int(min(100, max(0, percent)).rounded())
    }

    static func fillFraction(_ percent: Double?) -> Double {
        guard let percent, let displayPercent = displayPercent(percent), displayPercent > 0 else { return 0 }
        return min(1, percent / 100)
    }

    func labelColor(in scheme: ColorScheme, normal: Color = .primary) -> Color {
        let dark = scheme == .dark
        switch self {
        case .missing: return .secondary
        case .abundant: return normal
        case .amber: return Self.color(dark ? 0xF0A229 : 0xB26200)
        case .low: return Self.color(dark ? 0xFF8A2B : 0xD94E00)
        case .critical: return Self.color(dark ? 0xFF453A : 0xD32F2F)
        }
    }

    func linearGradient(for window: Window) -> LinearGradient {
        let (start, end) = endpoints(for: window)
        return LinearGradient(colors: [start, end], startPoint: .leading, endPoint: .trailing)
    }

    func fullRingGradient(for window: Window) -> LinearGradient {
        let (start, end) = endpoints(for: window)
        return LinearGradient(colors: [start, end], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func angularGradient(for window: Window, sweep: Double) -> AngularGradient {
        let (start, end) = endpoints(for: window)
        if sweep > 350 {
            // Blend around 12 o'clock when the orb's round caps nearly meet or overlap.
            return AngularGradient(stops: [.init(color: start, location: 0), .init(color: end, location: CGFloat(350) / CGFloat(360)),
                                           .init(color: start, location: 1)],
                                   center: .center, startAngle: .zero, endAngle: .degrees(360))
        }
        return AngularGradient(colors: [start, end], center: .center,
                               startAngle: .zero, endAngle: .degrees(max(sweep, 1)))
    }

    private func endpoints(for window: Window) -> (Color, Color) {
        let hex: (UInt32, UInt32)
        switch self {
        case .missing: return (.secondary, .secondary)
        case .abundant: hex = window == .fiveHour ? (0x005CE6, 0x1A94FF) : (0x007A87, 0x00B5C2)
        case .amber: hex = (0xB86800, 0xDF8A00)
        case .low: hex = (0xD94E00, 0xFF801A)
        case .critical: hex = (0xC81E1E, 0xFF453A)
        }
        return (Self.color(hex.0), Self.color(hex.1))
    }

    private static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
}
