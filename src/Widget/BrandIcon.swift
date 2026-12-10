import AppKit
import SwiftUI

enum PopoverBrand: String, CaseIterable {
    case openAI = "openai-blossom"
    case antigravity, emerald, gmail, outlook, google, gemini, claude

    var isTemplate: Bool { self == .openAI || self == .antigravity || self == .emerald }

    var image: NSImage? { Self.images[self] }

    private static let images: [Self: NSImage] = Dictionary(uniqueKeysWithValues: allCases.compactMap { brand in
        guard let url = Bundle.main.url(forResource: brand.rawValue, withExtension: "svg", subdirectory: "brands"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = brand.isTemplate
        return (brand, image)
    })

    static func account(email: String, googleAccount: Bool) -> Self? {
        guard let domain = email.split(separator: "@").last?.lowercased() else { return googleAccount ? .google : nil }
        switch domain {
        case "gmail.com", "googlemail.com": return .gmail
        case "outlook.com", "hotmail.com", "live.com": return googleAccount ? .google : .outlook
        default: return googleAccount ? .google : nil
        }
    }
}

struct PopoverBrandIcon: View {
    let brand: PopoverBrand?
    let size: CGFloat
    var fallback = "envelope"

    var body: some View {
        Group {
            if let brand, let image = brand.image {
                Image(nsImage: image)
                    .renderingMode(brand.isTemplate ? .template : .original)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: fallback).font(.system(size: size - 1, weight: .medium))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
