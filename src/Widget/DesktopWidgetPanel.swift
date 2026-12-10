import AppKit
import SwiftUI

final class DesktopWidgetPanel: NSPanel {
    private static func makeOrbMask(for layout: DesktopOrbLayout) -> NSImage {
        NSImage(size: layout.windowSize, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let path = layout.outline.path(in: layout.bodyRect(in: rect))
            // The SwiftUI path uses a top-left origin. The mask image draws bottom-up.
            context.saveGState()
            context.translateBy(x: 0, y: rect.minY + rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(NSColor.white.cgColor)
            context.addPath(path.cgPath)
            context.fillPath()
            context.restoreGState()
            return true
        }
    }

    private static let singleOrbMask = makeOrbMask(for: .single)
    private static let spectaclesOrbMask = makeOrbMask(for: .spectacles)

    private static let cardMask: NSImage = {
        let radius = DesktopQuotaCard.cornerRadius
        // Leave space for the full continuous curve before the stretchable center.
        let inset = ceil(radius * 2)
        let size = NSSize(width: inset * 2 + 1, height: inset * 2 + 1)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
            context.setFillColor(NSColor.white.cgColor)
            context.addPath(outline.path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        image.resizingMode = .stretch
        return image
    }()

    let tracking: DesktopWidgetTrackingView
    let host: NSHostingView<AnyView>
    var usesNativeClicks = false
    var onClick: (NSPoint) -> Void = { _ in }
    var onPressChanged: (Bool) -> Void = { _ in }
    var onDragStart: () -> Void = {}
    var onDragEnd: () -> Void = {}
    var canDrag: () -> Bool = { true }
    var makeMenu: () -> NSMenu? = { nil }

    private let isOrb: Bool
    private(set) var orbLayout: DesktopOrbLayout?
    private var mouseDown: (point: NSPoint, screenPoint: NSPoint, windowOrigin: NSPoint)?
    private var dragOffset = NSPoint.zero
    private var dragging = false

    init(rootView: AnyView, orbLayout: DesktopOrbLayout? = nil) {
        self.orbLayout = orbLayout
        isOrb = orbLayout != nil
        let initialFrame = NSRect(origin: .zero, size: orbLayout?.windowSize ?? NSSize(width: 40, height: 40))
        tracking = DesktopWidgetTrackingView(frame: initialFrame)
        host = DesktopWidgetHostingView(rootView: rootView)
        super.init(contentRect: initialFrame,
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        identifier = NSUserInterfaceItemIdentifier(isOrb ? "limitarc-desktop-orb" : "limitarc-desktop-card")
        title = isOrb ? "LimitArc 悬浮球" : "LimitArc 桌面卡片"
        isReleasedWhenClosed = false
        hasShadow = false
        hidesOnDeactivate = false
        allowsToolTipsWhenApplicationIsInactive = true
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]

        tracking.material = .popover
        tracking.blendingMode = .behindWindow
        tracking.state = .active
        tracking.wantsLayer = true
        if let orbLayout {
            setOrbLayout(orbLayout)
        } else {
            tracking.layer?.cornerRadius = DesktopQuotaCard.cornerRadius
            tracking.layer?.cornerCurve = .continuous
            tracking.layer?.masksToBounds = true
            tracking.maskImage = Self.cardMask
        }
        tracking.addTrackingArea(NSTrackingArea(rect: .zero,
                                                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                owner: tracking, userInfo: nil))
        host.frame = tracking.bounds
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.isOpaque = false
        host.layer?.backgroundColor = NSColor.clear.cgColor
        if isOrb {
            // Keep the feathered outline shadow outside the vibrancy mask.
            let canvas = NSView(frame: tracking.frame)
            tracking.autoresizingMask = [.width, .height]
            canvas.addSubview(tracking)
            canvas.addSubview(host)
            contentView = canvas
        } else {
            tracking.addSubview(host)
            contentView = tracking
        }
        isOpaque = false
        backgroundColor = .clear
    }

    func setOrbLayout(_ layout: DesktopOrbLayout) {
        orbLayout = layout
        tracking.maskImage = layout == .spectacles ? Self.spectaclesOrbMask : Self.singleOrbMask
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            if let menu = makeMenu() { NSMenu.popUpContextMenu(menu, with: event, for: tracking) }
            return
        }
        if usesNativeClicks {
            super.sendEvent(event)
            return
        }
        switch event.type {
        case .leftMouseDown:
            mouseDown = (event.locationInWindow, convertPoint(toScreen: event.locationInWindow), frame.origin)
            dragOffset = .zero
            dragging = false
            onPressChanged(true)
        case .leftMouseDragged:
            updateDrag(with: event)
        case .leftMouseUp:
            guard let mouseDown else { return }
            if isOrb { updateDrag(with: event) }
            self.mouseDown = nil
            if dragging {
                if canDrag() { onDragEnd() }
            } else {
                onClick(mouseDown.point)
            }
            onPressChanged(false)
        default:
            super.sendEvent(event)
        }
    }

    private func updateDrag(with event: NSEvent) {
        guard let mouseDown else { return }
        if isOrb {
            let point = convertPoint(toScreen: event.locationInWindow)
            dragOffset = NSPoint(x: point.x - mouseDown.screenPoint.x, y: point.y - mouseDown.screenPoint.y)
        } else {
            dragOffset.x += event.deltaX
            dragOffset.y -= event.deltaY
        }
        if !dragging && DesktopOrbTriggerMode.isDrag(from: .zero, to: dragOffset) {
            dragging = true
            if isOrb || canDrag() { onDragStart() }
        }
        if dragging && canDrag() {
            setFrameOrigin(NSPoint(x: mouseDown.windowOrigin.x + dragOffset.x,
                                   y: mouseDown.windowOrigin.y + dragOffset.y))
        }
    }
}

final class DesktopWidgetTrackingView: NSVisualEffectView {
    var onPointerChanged: () -> Void = {}

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { onPointerChanged() }
    override func mouseExited(with event: NSEvent) { onPointerChanged() }
}

private final class DesktopWidgetHostingView: NSHostingView<AnyView> {
    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
