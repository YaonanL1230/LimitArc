import AppKit
import SwiftUI

// One tooltip above the scroll views, with a short dwell and no click target.
final class PopoverEmailHelp: NSObject {
    private weak var surface: NSView?
    private weak var target: PopoverEmailHelpTarget?
    private var request: Timer?
    private var bubble: NSView?

    init(surface: NSView) { self.surface = surface }

    func enter(_ target: PopoverEmailHelpTarget) {
        guard self.target !== target else { return }
        dismiss()
        self.target = target
        let timer = Timer(timeInterval: 0.18, target: self, selector: #selector(showPending), userInfo: nil, repeats: false)
        request = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func exit(_ target: PopoverEmailHelpTarget) {
        if self.target === target { dismiss() }
    }

    func dismiss() {
        request?.invalidate()
        request = nil
        target = nil
        bubble?.removeFromSuperview()
        bubble = nil
    }

    @objc private func showPending() {
        request = nil
        guard let target, let surface, let window = surface.window, window === target.window, window.isVisible,
              !target.visibleRect.isEmpty else { return }
        let available = surface.bounds.insetBy(dx: 8, dy: 6)
        let view = EmailHelpBubble(text: target.text, maxWidth: available.width)
        let size = view.frame.size
        let anchor = surface.convert(target.visibleRect, from: target)
        let x = min(max(anchor.minX, available.minX), available.maxX - size.width)
        let below = anchor.minY - size.height - 4
        let y = below >= available.minY ? below : max(available.minY, min(anchor.maxY + 4, available.maxY - size.height))
        view.setFrameOrigin(NSPoint(x: x, y: y))
        view.identifier = NSUserInterfaceItemIdentifier("popover-email-tooltip")
        surface.addSubview(view, positioned: .above, relativeTo: nil)
        bubble = view
    }
}

private final class EmailHelpBubble: NSView {
    private static let horizontalPadding: CGFloat = 8
    private static let verticalPadding: CGFloat = 5
    private static let drawingOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    private let label: NSAttributedString

    init(text: String, maxWidth: CGFloat) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byCharWrapping
        label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ])
        let textWidth = max(1, maxWidth - 2 * Self.horizontalPadding)
        let size = label.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                      options: Self.drawingOptions).size
        super.init(frame: NSRect(x: 0, y: 0, width: min(textWidth, ceil(size.width)) + 2 * Self.horizontalPadding,
                                 height: ceil(size.height) + 2 * Self.verticalPadding))
    }

    required init?(coder: NSCoder) { return nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 6, yRadius: 6)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSColor.separatorColor.setStroke()
        shape.lineWidth = 0.5
        shape.stroke()
        label.draw(with: bounds.insetBy(dx: Self.horizontalPadding, dy: Self.verticalPadding), options: Self.drawingOptions)
    }
}

private struct PopoverEmailHelpKey: EnvironmentKey {
    static let defaultValue: PopoverEmailHelp? = nil
}

extension EnvironmentValues {
    var popoverEmailHelp: PopoverEmailHelp? {
        get { self[PopoverEmailHelpKey.self] }
        set { self[PopoverEmailHelpKey.self] = newValue }
    }
}

extension View {
    func popoverEmailHelp(_ text: String, containsEmail: Bool) -> some View {
        Group {
            if containsEmail { accessibilityHint(text) }
            else { help(text) }
        }
        .background {
            if containsEmail {
                EmailHelpAnchor(text: text).accessibilityHidden(true)
            }
        }
    }
}

private struct EmailHelpAnchor: NSViewRepresentable {
    @Environment(\.popoverEmailHelp) private var presenter
    let text: String

    func makeNSView(context: Context) -> PopoverEmailHelpTarget {
        let view = PopoverEmailHelpTarget()
        view.clipsToBounds = true
        return view
    }

    func updateNSView(_ view: PopoverEmailHelpTarget, context: Context) {
        view.presenter = presenter
        view.text = text
    }

    static func dismantleNSView(_ view: PopoverEmailHelpTarget, coordinator: ()) {
        view.presenter?.exit(view)
    }
}

final class PopoverEmailHelpTarget: NSView {
    weak var presenter: PopoverEmailHelp?
    var text = ""

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func ensureTrackingArea() {
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        ensureTrackingArea()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { ensureTrackingArea() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { presenter?.exit(self) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        if !text.isEmpty { presenter?.enter(self) }
    }

    override func mouseExited(with event: NSEvent) {
        presenter?.exit(self)
    }
}
