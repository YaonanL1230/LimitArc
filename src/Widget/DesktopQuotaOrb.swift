import CoreGraphics
import SwiftUI

struct SpectaclesOrbShape: Shape {
    func path(in rect: CGRect) -> Path {
        let layout = DesktopOrbLayout.spectacles
        let width = layout.bodySize.width
        let height = layout.bodySize.height
        let left = layout.lensCenter(at: 0)
        let right = layout.lensCenter(at: 1)
        let radius = height / 2
        let topWaist = CGPoint(x: width / 2, y: 8.5)
        let bottomWaist = CGPoint(x: width / 2, y: height - 4.5)
        let tangent50 = CoreGraphics.tan(50 * CGFloat.pi / 180)
        let tangent60 = CoreGraphics.tan(60 * CGFloat.pi / 180)

        func point(on center: CGPoint, at degrees: Double) -> CGPoint {
            let angle = CGFloat(degrees) * CGFloat.pi / 180
            return CGPoint(x: center.x + radius * CoreGraphics.cos(angle), y: center.y + radius * CoreGraphics.sin(angle))
        }

        // Each shoulder meets its circular lobe at a tangent.
        let upperLeft = point(on: left, at: -50)
        let upperRight = point(on: right, at: -130)
        let lowerRight = point(on: right, at: 120)
        let lowerLeft = point(on: left, at: 60)
        var outline = Path()
        outline.move(to: upperLeft)
        outline.addCurve(to: topWaist, control1: CGPoint(x: upperLeft.x + 4, y: upperLeft.y + 4 / tangent50),
                         control2: CGPoint(x: topWaist.x - 4, y: topWaist.y))
        outline.addCurve(to: upperRight, control1: CGPoint(x: topWaist.x + 4, y: topWaist.y),
                         control2: CGPoint(x: upperRight.x - 4, y: upperRight.y + 4 / tangent50))
        outline.addArc(center: right, radius: radius, startAngle: .degrees(-130), endAngle: .degrees(120), clockwise: false)
        outline.addCurve(to: bottomWaist, control1: CGPoint(x: lowerRight.x - 2.5, y: lowerRight.y - 2.5 / tangent60),
                         control2: CGPoint(x: bottomWaist.x + 5, y: bottomWaist.y))
        outline.addCurve(to: lowerLeft, control1: CGPoint(x: bottomWaist.x - 5, y: bottomWaist.y),
                         control2: CGPoint(x: lowerLeft.x + 2.5, y: lowerLeft.y - 2.5 / tangent60))
        outline.addArc(center: left, radius: radius, startAngle: .degrees(60), endAngle: .degrees(310), clockwise: false)
        outline.closeSubpath()
        return outline.applying(CGAffineTransform(a: rect.width / width, b: 0, c: 0, d: rect.height / height,
                                                 tx: rect.minX, ty: rect.minY))
    }
}

extension DesktopOrbLayout {
    var outline: AnyShape {
        self == .spectacles ? AnyShape(SpectaclesOrbShape()) : AnyShape(Circle())
    }
}

struct DesktopQuotaOrb: View {
    @Environment(\.colorScheme) private var colorScheme
    let presentation: DesktopOrbPresentation

    var body: some View {
        let layout = presentation.layout
        let outline = layout.outline
        let dark = colorScheme == .dark
        let darkSpectacles = dark && layout == .spectacles

        ZStack {
            outline.stroke(Color.black.opacity(dark ? 0.40 : 0.27), lineWidth: 2)
                .blur(radius: 1.8)
                .offset(y: 1)

            outline.fill(dark ? Color(white: 0.065).opacity(0.72) : Color.white.opacity(0.34))
            outline.fill(LinearGradient(colors: [Color.white.opacity(dark ? 0.09 : 0.40),
                                                 Color.white.opacity(dark ? 0.02 : 0.15),
                                                 Color.black.opacity(dark ? 0.10 : 0.025)],
                                        startPoint: .top, endPoint: .bottom))
            outline.stroke(LinearGradient(colors: [Color.white.opacity(darkSpectacles ? 0.62 : dark ? 0.40 : 0.78),
                                                    darkSpectacles ? Color.white.opacity(0.16) : Color.primary.opacity(dark ? 0.16 : 0.10)],
                                           startPoint: .top, endPoint: .bottom), lineWidth: 1.5)
                .clipShape(outline)

            ForEach(presentation.lenses.indices, id: \.self) { index in
                let lens = presentation.lenses[index]
                ConcentricOrbGauge(quota: lens.quota)
                    .frame(width: DesktopOrbLayout.diameter, height: DesktopOrbLayout.diameter)
                    .position(layout.lensCenter(at: index))
            }

            if layout == .spectacles {
                HStack(spacing: 3) {
                    nose(.openAI, lens: 0)
                    nose(.antigravity, lens: 1)
                }
                .position(x: layout.bodySize.width / 2, y: 31)
                .accessibilityHidden(true)
            }
        }
        .frame(width: layout.bodySize.width, height: layout.bodySize.height)
        .padding(DesktopOrbLayout.margin)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("LimitArc")
        .accessibilityValue(presentation.tooltip)
    }

    private func nose(_ icon: PopoverBrand, lens: Int) -> some View {
        PopoverBrandIcon(brand: icon, size: 7.5)
            .foregroundStyle(.primary)
            .opacity(presentation.lenses[lens].hasQuota ? 0.78 : 0.38)
    }
}
