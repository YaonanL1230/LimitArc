import AppKit
import SwiftUI

enum PopoverAppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var nativeAppearance: NSAppearance? {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: highContrast ? .accessibilityHighContrastAqua : .aqua)
        case .dark: return NSAppearance(named: highContrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
        }
    }
}

enum PopoverPalette: String, CaseIterable, Identifiable {
    case ocean, graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ocean: return "海蓝配色"
        case .graphite: return "石墨配色"
        }
    }

    var accent: NSColor {
        switch self {
        case .ocean: return Self.oceanAccent
        case .graphite: return Self.graphiteAccent
        }
    }

    var swatches: (light: Color, dark: Color) {
        let hex = self == .ocean ? (0x164B88 as UInt32, 0x9CC8FF as UInt32) : (0x39485D, 0xBCC9D8)
        return (srgbColor(hex.0), srgbColor(hex.1))
    }

    private static let oceanAccent = adaptiveColor(light: 0x164B88, dark: 0x9CC8FF)
    private static let graphiteAccent = adaptiveColor(light: 0x39485D, dark: 0xBCC9D8)
}

enum QuotaWarning {
    case low, critical

    init?(scale: QuotaColorScale) {
        switch scale {
        case .critical: self = .critical
        case .low: self = .low
        default: return nil
        }
    }
}

enum PopoverStatusColor {
    static let caution = adaptiveColor(light: 0x784100, dark: 0xFFC17D)
    static let critical = adaptiveColor(light: 0x9B203C, dark: 0xFFA1AE)
    static let healthy = adaptiveColor(light: 0x185C3B, dark: 0x8CE1AA)
}

private func srgbColor(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
}

private func adaptiveColor(light: UInt32, dark: UInt32) -> NSColor {
    NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                       green: CGFloat((hex >> 8) & 255) / 255,
                       blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

private struct PopoverPaletteKey: EnvironmentKey {
    static let defaultValue = PopoverPalette.ocean
}

extension EnvironmentValues {
    var popoverPalette: PopoverPalette {
        get { self[PopoverPaletteKey.self] }
        set { self[PopoverPaletteKey.self] = newValue }
    }
}
