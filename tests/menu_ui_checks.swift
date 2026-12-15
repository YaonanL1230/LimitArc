import SwiftUI

// Use the real popover with isolated state and an offscreen anchor.
final class PopoverFixture {
    let window: NSWindow
    let host: PopoverHost
    var view: NSView { host.popover.contentViewController!.view }

    private var scrollViews: [NSScrollView] {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap(scrollViews(in:))
        }
        return scrollViews(in: view)
    }

    var scrollView: NSScrollView? {
        scrollViews.first { abs($0.bounds.width - view.bounds.width) < 1 }
    }

    var quickSwitch: NSScrollView? {
        scrollViews.first { $0.bounds.width < view.bounds.width - 1 && $0.bounds.height == 24 }
    }

    func clickQuickSwitch(fromTrailing offset: CGFloat) {
        let rect = view.convert(quickSwitch!.bounds, from: quickSwitch!)
        click(x: rect.maxX - offset, fromTop: view.bounds.maxY - rect.midY)
    }

    func clickQuickSwitch(accountEmail: String) {
        let strip = view.convert(quickSwitch!.bounds, from: quickSwitch!)
        let top = view.bounds.maxY - strip.midY
        let target = emailTarget(accountEmail, x: nil, fromTop: top)!
        let frame = view.convert(target.visibleRect, from: target)
        click(x: frame.midX, fromTop: top)
    }

    var contentTop: CGFloat {
        let scroll = scrollView!
        return view.bounds.maxY - view.convert(scroll.bounds, from: scroll).maxY
    }

    var moreButtonFrame: NSRect? {
        func findAnchor(in view: NSView) -> NSView? {
            if view.identifier?.rawValue == "popover-more-anchor" { return view }
            return view.subviews.lazy.compactMap(findAnchor(in:)).first
        }
        guard let anchor = findAnchor(in: view) else { return nil }
        return view.convert(anchor.bounds, from: anchor)
    }

    func chooseMoreItem(_ title: String?, check: @escaping (NSMenu) -> Void = { _ in }) {
        for attempt in 0..<2 {
            NSApp.activate(ignoringOtherApps: true)
            view.window?.makeKey()
            let input = NativeMenuInput(identifier: "popover-more-menu", selection: title, check: check)
            defer { input.stop() }
            let frame = moreButtonFrame!
            click(x: frame.midX, fromTop: view.bounds.maxY - frame.midY)
            assert(input.opened, "The More button must open a native NSMenu")
            assert(!input.timedOut, "The native menu must stop tracking after selection")
            if input.completed { return }
            assert(attempt == 0, "The native menu must process the selected item before closing")
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    init(host: PopoverHost) {
        self.host = host
        window = NSWindow(contentRect: NSRect(x: -25_000, y: -25_000, width: 80, height: 30),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.orderFrontRegardless()
        host.popover.animates = false
        show()
    }

    func show() { host.show(anchoredTo: window.contentView!) }

    func close() {
        host.close()
        window.orderOut(nil)
    }

    func sendKey(_ key: String, code: UInt16 = 0, modifiers: NSEvent.ModifierFlags = .command, window: NSWindow? = nil) {
        guard let window = window ?? view.window else { preconditionFailure("Missing popover window") }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: key,
                                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        NSApp.sendEvent(event)
    }

    func click(x: CGFloat, fromTop top: CGFloat) {
        let point = view.convert(NSPoint(x: x, y: view.bounds.height - top), to: nil)
        let panelWindow = view.window!
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                             windowNumber: panelWindow.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
    }

    func editAlias(after title: String, fromTop top: CGFloat, initialValue: String, newValue: String,
                   response: NSApplication.ModalResponse = .alertFirstButtonReturn) {
        // Let SwiftUI update the button's position after a name or account change.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
        view.layoutSubtreeIfNeeded()
        let nameWidth = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]).width
        let x = PopoverLayout.margin + 14 + 5 + nameWidth + 5 + 10
        let respond = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                func nameField(in view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable { return field }
                    return view.subviews.lazy.compactMap(nameField(in:)).first
                }
                guard let window = NSApp.modalWindow, let content = window.contentView,
                      let field = nameField(in: content) else { preconditionFailure("The pencil must open the name editor") }
                assert(field.stringValue == initialValue)
                window.makeFirstResponder(nil)
                field.stringValue = newValue
                NSApp.stopModal(withCode: response)
            }
        }
        RunLoop.main.add(respond, forMode: .modalPanel)
        defer { respond.invalidate() }
        click(x: x, fromTop: top)
        assert(!respond.isValid, "The pencil beside \(title) must work without hovering")
    }

    func emailTarget(_ email: String, x: CGFloat?, fromTop top: CGFloat) -> PopoverEmailHelpTarget? {
        func findTarget(in candidate: NSView) -> PopoverEmailHelpTarget? {
            if let target = candidate as? PopoverEmailHelpTarget, target.text.hasPrefix(email) {
                let rect = view.convert(target.visibleRect, from: target)
                if rect.contains(NSPoint(x: x ?? rect.midX, y: view.bounds.maxY - top)) { return target }
            }
            return candidate.subviews.lazy.compactMap(findTarget(in:)).first
        }
        view.layoutSubtreeIfNeeded()
        return findTarget(in: view)
    }

    private func hoverEvent(_ type: NSEvent.EventType, target: PopoverEmailHelpTarget) -> NSEvent {
        let point = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
        return NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                     windowNumber: view.window!.windowNumber, context: nil,
                                     eventNumber: 0, trackingNumber: 0, userData: nil)!
    }

    func checkEmailHover(_ email: String, x: CGFloat? = nil, fromTop top: CGFloat, preview: String? = nil,
                         appearance: NSAppearance.Name = .aqua) throws {
        func bubble() -> NSView? {
            view.subviews.first { $0.identifier?.rawValue == "popover-email-tooltip" }
        }
        guard let target = emailTarget(email, x: x, fromTop: top) else { preconditionFailure("Missing email hover target for \(email)") }
        let trackingDeadline = Date(timeIntervalSinceNow: 0.5)
        while target.trackingAreas.isEmpty && Date() < trackingDeadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        assert(target.trackingAreas.contains { $0.options.contains(.mouseEnteredAndExited) })
        assert(target.bounds.contains(target.visibleRect), "Hover tracking stays inside the visible target")

        target.mouseEntered(with: hoverEvent(.mouseEntered, target: target))
        assert(bubble() == nil, "Passing across an account should not immediately show a tooltip")
        target.mouseExited(with: hoverEvent(.mouseExited, target: target))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.22))
        assert(bubble() == nil, "Exiting cancels the pending tooltip")

        target.mouseEntered(with: hoverEvent(.mouseEntered, target: target))
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while bubble() == nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        guard let bubbleView = bubble() else { preconditionFailure("The email should appear within half a second") }
        assert(view.bounds.contains(bubbleView.frame) && bubbleView.hitTest(.zero) == nil)
        let anchor = view.convert(target.visibleRect, from: target)
        let gapBelow = anchor.minY - bubbleView.frame.maxY
        let gapAbove = bubbleView.frame.minY - anchor.maxY
        assert(abs(gapBelow - 4) < 1 || abs(gapAbove - 4) < 1, "The tooltip is anchored to the hovered target")
        if let preview { try savePopoverPreview(view, as: preview, appearance: appearance) }
        target.mouseExited(with: hoverEvent(.mouseExited, target: target))
        assert(bubble() == nil, "The tooltip clears immediately when the pointer leaves")
    }

    func hasActiveBackground(on tile: PopoverTile, fromTop top: CGFloat) -> Bool {
        view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: bitmap)
        }
        let scaleX = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / view.bounds.height
        let tileStep = (view.bounds.width - 28) / CGFloat(PopoverTile.allCases.count)
        let accentX = Int((28 + tileStep * CGFloat(tile.rawValue - 1)) * scaleX)
        let accent = bitmap.colorAt(x: accentX, y: Int(23 * scaleY))!.usingColorSpace(.sRGB)!
        let y = Int(top * scaleY)
        guard let margin = bitmap.colorAt(x: Int(4 * scaleX), y: y)?.usingColorSpace(.sRGB) else { return false }
        func distanceFromAccent(_ color: NSColor) -> CGFloat {
            abs(color.redComponent - accent.redComponent)
                + abs(color.greenComponent - accent.greenComponent) + abs(color.blueComponent - accent.blueComponent)
        }
        // Sample the tint on both sides of the row, outside its text and icons.
        return [14, view.bounds.width - 14].allSatisfy { x in
            guard let color = bitmap.colorAt(x: Int(x * scaleX), y: y)?.usingColorSpace(.sRGB) else { return false }
            return distanceFromAccent(color) + 0.035 < distanceFromAccent(margin)
        }
    }
}

private final class NativeMenuInput: NSObject {
    let identifier: NSUserInterfaceItemIdentifier
    let selection: String?
    let check: (NSMenu) -> Void
    private(set) var opened = false
    private(set) var completed = false
    private(set) var timedOut = false
    private weak var menu: NSMenu?
    private var inputTimer: Timer?
    private var timeout: Timer?

    init(identifier: String, selection: String?, check: @escaping (NSMenu) -> Void) {
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        self.selection = selection
        self.check = check
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(track(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
    }

    func stop() {
        inputTimer?.invalidate()
        timeout?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func track(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, menu.identifier == identifier else { return }
        self.menu = menu
        opened = true
        let input = Timer(timeInterval: 0.0, target: self, selector: #selector(sendSelection), userInfo: nil, repeats: false)
        let timeout = Timer(timeInterval: 1, target: self, selector: #selector(cancelOnTimeout), userInfo: nil, repeats: false)
        self.inputTimer = input
        self.timeout = timeout
        for timer in [input, timeout] {
            RunLoop.main.add(timer, forMode: .eventTracking)
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    @objc private func sendSelection() {
        guard let menu else { return }
        check(menu)
        if let selection {
            // Dispatch the native item without relying on the physical pointer's highlight.
            let index = menu.indexOfItem(withTitle: selection)
            assert(index >= 0 && menu.items[index].isEnabled)
            let item = menu.items[index]
            assert(NSApp.sendAction(item.action!, to: item.target, from: item))
        }
        completed = true
        menu.cancelTrackingWithoutAnimation()
    }

    @objc private func cancelOnTimeout() {
        timedOut = true
        menu?.cancelTrackingWithoutAnimation()
    }

}

func waitForPopover(line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date(timeIntervalSinceNow: 2)
    while !condition(), Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.015))
    }
    precondition(condition(), "Popover check timed out at line \(line)")
}

func savePopoverPreview(_ view: NSView, as name: String, appearance: NSAppearance.Name = .aqua) throws {
    guard let directory = ProcessInfo.processInfo.environment["CODEX_WAKE_UI_PREVIEWS"] else { return }
    let folder = URL(fileURLWithPath: directory, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let original = view.appearance
    defer { view.appearance = original }
    view.appearance = NSAppearance(named: appearance)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
    view.layoutSubtreeIfNeeded()
    var preview: Data?
    view.effectiveAppearance.performAsCurrentDrawingAppearance {
        guard let bmp = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bmp)
        preview = bmp.representation(using: .png, properties: [:])
    }
    try preview?.write(to: folder.appendingPathComponent(name + ".png"))
}

func assertLimitArcStatusItem(_ menu: MenuApp) {
    let button = menu.item.button!
    assert(button.image !== AppBrand.icon && button.image?.isTemplate == false)
    assert(button.image?.size == NSSize(width: 18, height: 18))
    assert(button.title.isEmpty && button.imagePosition == .imageOnly)
    assert(menu.item.length == NSStatusItem.squareLength)
    assert(button.toolTip == "LimitArc" && button.accessibilityLabel() == "LimitArc")
    assert(button.target === menu && button.action == #selector(MenuApp.toggle(_:)))
}

func assertStatusIconPixels(_ image: NSImage, appearance: NSAppearance.Name,
                            dot: (Int, Int, Int), dark: Bool) {
    let scale = 4
    let size = 18 * scale
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
        image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
    }

    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    func pixel(_ x: Double, _ y: Double) -> (Int, Int, Int, Int) {
        let row = size - 1 - Int(y * Double(scale))
        let offset = row * context.bytesPerRow + 4 * Int(x * Double(scale))
        return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]), Int(bytes[offset + 3]))
    }
    func check(_ color: (Int, Int, Int, Int), _ rgb: (Int, Int, Int), alpha: Int) {
        for (actual, expected) in [(color.0, rgb.0), (color.1, rgb.1), (color.2, rgb.2), (color.3, alpha)] {
            assert(abs(actual - expected) <= 2)
        }
    }

    for (x, y) in [(0.25, 0.25), (0.25, 17.75), (17.75, 0.25), (17.75, 17.75), (9, 5), (15.5, 12.5)] {
        assert(pixel(x, y).3 == 0, "The background and the gap must stay transparent")
    }
    let stroke = dark ? (255, 255, 255) : (0, 0, 0)
    check(pixel(1.75, 9), stroke, alpha: dark ? 255 : 224)
    check(pixel(10.5, 10.5), stroke, alpha: dark ? 255 : 224)
    check(pixel(14.125, 14.125), dot, alpha: 255)
}

// AppKit view and popover tests, with no login mutation, server query, or live menu.
let resetWindow = QuotaWindow(minutes: 300, remainingPercent: 12, resetsAt: 200)
assert(resetWindow.displayedPercent(updatedAt: 100, now: Date(timeIntervalSince1970: 199)) == 12)
assert(resetWindow.displayedPercent(updatedAt: 100, now: Date(timeIntervalSince1970: 200)) == 100)
assert(resetWindow.displayedPercent(updatedAt: 201, now: Date(timeIntervalSince1970: 202)) == 12)
assert(resetWindow.displayedPercent(updatedAt: nil, now: Date(timeIntervalSince1970: 202)) == 12)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

@MainActor func checkFullRingRendering() {
    assert(!ConcentricOrbGauge.isFullRing(nil) && !ConcentricOrbGauge.isFullRing(0))
    assert(!ConcentricOrbGauge.isFullRing(93.99) && ConcentricOrbGauge.isFullRing(94) && ConcentricOrbGauge.isFullRing(100))
    let renderer = ImageRenderer(content: ConcentricOrbGauge(quota: .init(fiveHour: 100, weekly: 97))
        .frame(width: 40, height: 40))
    renderer.scale = 2
    let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
    func color(_ x: Int, _ y: Int) -> NSColor {
        bitmap.colorAt(x: x * 2, y: y * 2)!.usingColorSpace(.sRGB)!
    }
    let leftOfTop = color(19, 4)
    let rightOfTop = color(21, 4)
    assert(leftOfTop.alphaComponent > 0.9 && rightOfTop.alphaComponent > 0.9)
    assert(abs(leftOfTop.greenComponent - rightOfTop.greenComponent) < 0.05, "The full outer ring is continuous at 12 o’clock")
    assert(abs(color(9, 9).greenComponent - color(31, 31).greenComponent) > 0.10, "The full outer ring keeps its diagonal gradient")
    let fullWeekly = color(20, 8)
    assert(fullWeekly.alphaComponent > 0.9 && fullWeekly.greenComponent > 0.4, "97% closes the weekly ring")
    assert(abs(color(19, 8).greenComponent - color(21, 8).greenComponent) < 0.05,
           "The near-full inner ring is continuous at 12 o’clock")
}

MainActor.assumeIsolated { checkFullRingRendering() }

do {
    let name = "LimitArcStatusTabChecks.\(UUID())"
    let preferences = UserDefaults(suiteName: name)!
    defer { preferences.removePersistentDomain(forName: name) }
    let status = MenuApp(antigravityProvider: GoogleAntigravityQuotaProvider(reader: { .init(groups: []) }), preferences: preferences)
    status.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    defer { NSStatusBar.system.removeStatusItem(status.item) }
    let now = Date()
    var codex = Snapshot()
    codex.currentName = "oauth"
    codex.cards = [.init(email: "test@example.invalid", name: "oauth", state: "enabled",
                         quota: .init(windows: [.init(minutes: 300, remainingPercent: 86, resetsAt: nil),
                                                .init(minutes: 10080, remainingPercent: 69, resetsAt: nil)],
                                      updatedAt: now.timeIntervalSince1970, error: "", stale: false))]
    let groupID = AntigravityQuotaGroup.ID(name: "Claude / GPT", occurrence: 0)
    let bucket = AntigravityQuotaBucket(id: .init(group: groupID, bucketID: "weekly", occurrence: 0), name: nil,
                                       window: "weekly", remainingFraction: 0, resetTime: nil)
    let group = AntigravityQuotaGroup(id: groupID, name: groupID.name, description: nil, buckets: [bucket])
    let geminiID = AntigravityQuotaGroup.ID(name: "Gemini", occurrence: 0)
    let gemini = AntigravityQuotaGroup(id: geminiID, name: geminiID.name, description: nil, buckets: [
        .init(id: .init(group: geminiID, bucketID: "weekly", occurrence: 0), name: nil,
              window: "weekly", remainingFraction: 1, resetTime: nil),
    ])
    let reading = AntigravityQuotaSnapshot(accountID: AntigravityQuotaSnapshot.currentAccountID, groups: [gemini, group], fetchedAt: now)
    status.antigravityState = .init(status: .success, snapshot: reading, isStale: false, lastError: nil, retryAt: nil)
    status.snapshot = codex
    let fixture = PopoverFixture(host: status.panelHost)
    defer { fixture.close() }
    func dot(_ color: (Int, Int, Int)) {
        assertLimitArcStatusItem(status)
        assertStatusIconPixels(status.item.button!.image!, appearance: .aqua, dot: color, dark: false)
    }
    let mint = (0, 200, 133)
    let red = (255, 59, 48)
    assert(status.panelModel.selection.tile == .overview)
    dot(mint)
    let pools = status.desktopCard.settingsMenu().item(withTitle: "Antigravity 显示池")!.submenu!
    func selectPool(_ pool: DesktopAntigravityPool) {
        let item = pools.item(withTitle: pool.title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    selectPool(.claude)
    dot(red)
    fixture.sendKey("2")
    assert(status.panelModel.selection.tile == .codex)
    dot(mint)
    fixture.sendKey("3")
    assert(status.panelModel.selection.tile == .antigravity)
    dot(red)
    selectPool(.gemini)
    dot(mint)
    selectPool(.auto)
    dot(red)
    fixture.sendKey("1")
    assert(status.panelModel.selection.tile == .overview)
    dot(red)
    waitForPopover { fixture.view.bounds.width == 368 }
    fixture.click(x: 184, fromTop: 40)
    assert(status.panelModel.selection.tile == .codex)
    dot(mint)
    codex.currentIsAPI = true
    codex.currentName = "external"
    status.snapshot = codex
    dot(mint)
    fixture.sendKey("3")
    dot(red)
    fixture.host.close()
    status.publishPopover()
    dot(red)
    status.antigravityState = .init(status: .authenticationRequired, snapshot: reading, isStale: true,
                                    lastError: .authenticationRequired, retryAt: nil)
    status.publishPopover()
    dot(mint)
    print("Status item checks passed: tab clicks and shortcuts, routing, unauthenticated CLI, and retention after closing.")
}

for (percent, light, dark) in [
    (nil, (0, 200, 133), (48, 232, 168)),
    (20, (0, 200, 133), (48, 232, 168)),
    (19.99, (255, 149, 0), (255, 159, 10)),
    (5.01, (255, 149, 0), (255, 159, 10)),
    (5, (255, 59, 48), (255, 69, 58)),
    (0, (255, 59, 48), (255, 69, 58)),
] as [(Double?, (Int, Int, Int), (Int, Int, Int))] {
    let image = StatusItemIcon(lowestQuota: percent).makeImage()
    assertStatusIconPixels(image, appearance: .aqua, dot: light, dark: false)
    assertStatusIconPixels(image, appearance: .darkAqua, dot: dark, dark: true)
}
let normalStatusIcon = StatusItemIcon(lowestQuota: nil).makeImage()
assertStatusIconPixels(normalStatusIcon, appearance: .vibrantLight, dot: (0, 200, 133), dark: false)
assertStatusIconPixels(normalStatusIcon, appearance: .vibrantDark, dot: (48, 232, 168), dark: true)
assert(AppBrand.icon != nil && AppBrand.alert().icon === AppBrand.icon,
       "Alerts must use the icon specified by the bundle")
for brand in PopoverBrand.allCases {
    guard let image = brand.image else { preconditionFailure("Missing SVG for \(brand.rawValue)") }
    assert(!image.representations.isEmpty && image.isTemplate == brand.isTemplate)
}
assert(PopoverBrand.account(email: "fixture@outlook.com", googleAccount: false) == .outlook)
assert(PopoverBrand.account(email: "fixture@googlemail.com", googleAccount: true) == .gmail)
assert(PopoverBrand.account(email: "fixture@example.invalid", googleAccount: true) == .google)
assert(PopoverTile.allCases.map(\.title) == ["概览", "Codex", "Antigravity"])
assert(PopoverTile.allCases.map(\.rawValue) == [1, 2, 3] && PopoverTile(rawValue: 4) == nil)
let prefsName = "LimitArcPopoverTests." + UUID().uuidString
let testPreferences = UserDefaults(suiteName: prefsName)!
let menu = MenuApp(antigravityProvider: GoogleAntigravityQuotaProvider(reader: { .init(groups: []) }), preferences: testPreferences)
menu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

// Compact countdowns and warning thresholds reflect the actual quota windows.
let testClock = Date(timeIntervalSince1970: 1000)
let fiveHour = QuotaWindow(minutes: 300, remainingPercent: 19, resetsAt: 4661)
let weekly = QuotaWindow(minutes: 10_080, remainingPercent: 4, resetsAt: 4661)
let clockQuota = QuotaSnapshot(windows: [fiveHour, weekly], updatedAt: 900, error: "", stale: false)
let displayPair = PopoverQuotaPair(codex: clockQuota, now: testClock)
assert(displayPair.fiveHour.resetText(for: .fiveHour, now: testClock) == "1h 01m 后")
assert(displayPair.weekly.resetText(for: .weekly, now: testClock) == QuotaDisplayTime.compactTimestamp(Date(timeIntervalSince1970: 4661)))
assert(displayPair.fiveHour.warning == .low && displayPair.weekly.warning == .critical)
assert(displayPair.fiveHour.window == .fiveHour && displayPair.weekly.window == .weekly)
assert(PopoverQuotaReading(percent: 5).warning == .critical)
assert(PopoverQuotaReading(percent: 20).warning == nil)
let missingReading = PopoverQuotaReading()
assert(missingReading.percentText == "–" && missingReading.fraction == 0 && missingReading.warning == nil)
assert(missingReading.colorScale.labelColor(in: .light) == .secondary)
assert(missingReading.colorScale.labelColor(in: .dark) == .secondary)
let roundedZero = PopoverQuotaReading(percent: 0.2)
assert(roundedZero.percentText == "0%" && roundedZero.fraction == 0 && roundedZero.warning == .critical)
assert(PopoverQuotaReading(percent: 39.4).colorScale == .amber)
assert(PopoverQuotaReading(percent: 39.5).colorScale == .abundant)
let emeraldCheckTime = Date()
var emeraldStatus = PopoverEmeraldStatus(health: .init(phase: .verified, observation: nil, checkedAt: emeraldCheckTime, canCheck: true),
                                        week: EmeraldBin(successCount: 94, count: 6), automatic: true)
assert(emeraldStatus.inlineStatus(now: emeraldCheckTime) == "已连通 · \(QuotaDisplayTime.updatedClockString(emeraldCheckTime))")
let emeraldHelp = emeraldStatus.helpText(current: true, now: emeraldCheckTime)
assert(emeraldHelp.contains("监控连接 · 已连通") && emeraldHelp.contains("当前路由"))
assert(emeraldHelp.contains("最近检测 \(QuotaDisplayTime.compactTimestamp(emeraldCheckTime))"))
assert(emeraldHelp.contains("本周可用率 94.0%") && emeraldHelp.contains("确认断连 6 次") && emeraldHelp.contains("每 5 分钟"))
emeraldStatus.health = .init(phase: .detecting, observation: nil, checkedAt: emeraldCheckTime, canCheck: false)
assert(emeraldStatus.inlineStatus(now: emeraldCheckTime) == "检测中…")
assert(!emeraldStatus.helpText(current: false, now: emeraldCheckTime).contains("当前路由"))
let accessFailure = APIResponseObservation.Event(observedAt: emeraldCheckTime.timeIntervalSince1970,
                                                 expiresAt: Date.distantFuture.timeIntervalSince1970,
                                                 httpStatus: 401, outcome: .access)
emeraldStatus.health = .init(phase: .failed, observation: .init(latest: accessFailure, lastFailure: nil, activity: nil),
                            checkedAt: emeraldCheckTime, canCheck: true)
assert(emeraldStatus.inlineStatus(now: emeraldCheckTime) == "检测失败")
assert(emeraldStatus.helpText(current: false, now: emeraldCheckTime).contains("API 认证被拒绝"))
let passiveStreamFailure = APIResponseObservation.Event(observedAt: emeraldCheckTime.timeIntervalSince1970,
                                                        expiresAt: emeraldCheckTime.timeIntervalSince1970 + 600,
                                                        httpStatus: nil, outcome: .stream)
emeraldStatus.health = .init(phase: .failed,
                             observation: .init(latest: passiveStreamFailure, lastFailure: passiveStreamFailure, activity: nil),
                             checkedAt: emeraldCheckTime, canCheck: true, source: .passive,
                             note: "探针正常，但最近 Codex 调用失败")
assert(emeraldStatus.inlineStatus(now: emeraldCheckTime) == "调用失败 · \(QuotaDisplayTime.updatedClockString(emeraldCheckTime))")
assert(emeraldStatus.helpText(current: false, now: emeraldCheckTime).contains("最近调用"))
assert(emeraldStatus.helpText(current: false, now: emeraldCheckTime).contains("探针正常，但最近 Codex 调用失败"))
emeraldStatus.health = .init(phase: .detecting,
                             observation: .init(latest: passiveStreamFailure, lastFailure: passiveStreamFailure,
                                                activity: .init(observedAt: emeraldCheckTime.timeIntervalSince1970,
                                                                expiresAt: emeraldCheckTime.timeIntervalSince1970 + 600,
                                                                httpStatus: nil, outcome: .retrying)),
                             checkedAt: emeraldCheckTime, canCheck: true, source: .passive)
assert(emeraldStatus.inlineStatus(now: emeraldCheckTime) == "重试中…")
emeraldStatus.connection = APIConnection(
    name: "api-1", host: "gateway1.example", displayName: "Emerald API",
    probeModel: "gpt-6.1-terra", probeReasoningEffort: "low"
)
assert(emeraldStatus.helpText(current: false, now: emeraldCheckTime).contains("检测模型 gpt-6.1-terra (low)"))
assert(PopoverEmeraldStatus().inlineStatus(now: emeraldCheckTime) == "未检测")
let justBeforeReset = Date(timeIntervalSince1970: 4660.2)
assert(PopoverQuotaPair(codex: clockQuota, now: justBeforeReset).fiveHour.resetText(for: .fiveHour, now: justBeforeReset) == "<1m 后")
let justAfterReset = Date(timeIntervalSince1970: 4661)
let estimated = PopoverQuotaPair(codex: clockQuota, now: justAfterReset).fiveHour
assert(estimated.percent == 100 && estimated.resetText(for: .fiveHour, now: justAfterReset) == "已重置 · 估算")

let sample = """
{"targetTime":"06:00","targetTimezone":"Asia/Shanghai","targetTimes":["06:00","11:30"],"disabledTargetTimes":[],"today":{"state":"partial","text":"今日完成 1/2","details":"","periods":[{"time":"06:00","state":"succeeded","text":"已执行"},{"time":"11:30","state":"pending","text":"待执行"}]},"currentName":"a","target":"Target: 06:30 UTC+8 (local wake at 16:29)","powerMessage":"","launchAtLogin":true,"currentMessage":"active","apiConnections":[{"name":"api-1","host":"gateway1.example:8443","url":"https://gateway1.example:8443/v1","displayName":"Emerald API"}],"cards":[
  {"email":"very-long-account-name@outlook.com","name":"a","state":"enabled","plan":"Plus","active":true,
   "quota":{"updatedAt":1900000000,"stale":false,"error":"","windows":[{"minutes":300,"remainingPercent":20,"resetsAt":null},{"minutes":10080,"remainingPercent":21,"resetsAt":null}]}},
  {"email":"second@gmail.com","name":"b","state":"enabled","plan":"Plus","active":true,
   "quota":{"updatedAt":1900000100,"stale":false,"error":"","windows":[]}}
]}
"""
menu.snapshot = try! JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))

// Only measured, usable windows can justify a switch. The card itself still shows estimates.
do {
    let suite = UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    preferences.set(false, forKey: NotificationPreferences.enabledKey)
    let advisor = MenuApp(preferences: preferences)
    let now = Date().timeIntervalSince1970
    var snapshot = menu.snapshot
    snapshot.cards[0].quota = .init(windows: [.init(minutes: 300, remainingPercent: 4, resetsAt: now + 300)],
                                    updatedAt: now, stale: false)
    snapshot.cards[1].quota = .init(windows: [.init(minutes: 300, remainingPercent: 0, resetsAt: now - 1)],
                                    updatedAt: now - 5, stale: false)
    advisor.snapshot = snapshot
    assert(advisor.desktopCard.snapshot.codexAccounts.last?.fiveHourPercent == 100)
    assert(advisor.panelModel.data.codexRecommendation == nil)
    advisor.snapshot.cards[1].quota = .init(windows: [.init(minutes: 300, remainingPercent: 80, resetsAt: now + 60)],
                                             updatedAt: now, stale: true)
    assert(advisor.panelModel.data.codexRecommendation == nil)
    advisor.snapshot.cards[1].quota?.stale = false
    assert(advisor.panelModel.data.codexRecommendation?.targetID == "b")
    advisor.snapshot.cards[1].quota?.windows.append(.init(minutes: 43_200, remainingPercent: 0, resetsAt: now + 500))
    assert(advisor.panelModel.data.codexRecommendation == nil)
}

// A single snapshot read is in flight. A forced refresh supersedes narrower queued reads.
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("src")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try """
    import json, sys
    from pathlib import Path
    for line in sys.stdin:
        req = json.loads(line)
        with Path(__file__).with_name('calls').open('a') as output:
            print(req['action'], *req['arguments'], file=output)
        value = 10 if req['action'] == 'status' else 80
        quota = dict(windows=[dict(minutes=300, remainingPercent=value)], updatedAt=value, stale=False, error='')
        card = dict(name='a', email='a@example.invalid', state='enabled', quota=quota)
        status = dict(currentName='a', cards=[card], target='', powerMessage='', launchAtLogin=False, currentMessage='ok')
        print(json.dumps(dict(id=req['id'], code=0, output=json.dumps(status))), flush=True)
    """.write(to: source.appendingPathComponent("menu_backend.py"), atomically: true, encoding: .utf8)
    let app = MenuApp(preferences: testPreferences)
    app.root = root.path
    app.python = "/usr/bin/python3"
    defer { app.backendDaemon.stop() }
    app.refresh()
    app.refreshQuota(currentOnly: true)
    app.refreshQuota(force: true)
    app.refresh()
    assert(app.refreshing && !app.refreshingQuota)
    waitForPopover { !app.refreshing && !app.refreshingQuota }
    let calls = try String(contentsOf: source.appendingPathComponent("calls"), encoding: .utf8)
    assert(calls == "status\nquota-refresh --force\n")
    assert(app.snapshot.cards.first?.quota?.windows.first?.remainingPercent == 80)
}

// Config order wins over the snapshot, and later refreshes only update payloads.
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appendingPathComponent("config")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try Data(#"{"accounts":[{"name":"a"},{"name":"b"}]}"#.utf8).write(to: config.appendingPathComponent("defaults.json"))
    try Data(#"{"accounts":[{"name":"b","codex_home":".local/accounts/b"},{"name":"a"}]}"#.utf8)
        .write(to: config.appendingPathComponent("local.json"))
    let model = PopoverViewModel(projectRoot: root)
    var update = PopoverData()
    update.snapshot = menu.snapshot
    model.data = update
    assert(model.data.codexCards.map(\.name) == ["b", "a"])
    let classified = DesktopCardSnapshot(popover: model.data, projectRoot: root)
    assert(classified.codexAccounts.map(\.isSavedOAuth) == [true, false])
    assert(classified.activeOrbCodex == nil, "A configured shared CLI alias cannot supply the orb")
    update.snapshot.cards.reverse()
    update.snapshot.currentName = "b"
    update.snapshot.cards[0].displayName = "Verified B"
    model.data = update
    assert(model.data.codexCards.map(\.name) == ["b", "a"])
    assert(model.data.quickSwitchChoices(for: .codex).prefix(2).map(\.title) == ["Verified B", "very-long-account-name"])
    assert(model.data.quickSwitchChoices(for: .codex).prefix(2).map(\.current) == [true, false])

    let positions = PopoverViewModel(projectRoot: nil)
    positions.data = update
    assert(positions.data.codexCards.map(\.name) == ["a", "b"], "The fallback is independent of which account loads first")
    let second = update.snapshot.cards[0]
    update.snapshot.cards.removeFirst()
    positions.data = update
    assert(positions.data.codexCards.map(\.name) == ["a"])
    update.snapshot.cards.insert(second, at: 0)
    positions.data = update
    assert(positions.data.codexCards.map(\.name) == ["a", "b"], "A returning account retains its slot")
}

menu.openSettings()
let unifiedSettings = menu.accountManagerModel!
assert(AccountManagerModel.SettingsSection.allCases.map(\.title) ==
       ["通用与外观", "账号与连接", "桌面卡片", "定时唤醒", "通知与诊断"])
assert(unifiedSettings.selectedSection == .general)
assert(unifiedSettings.panelAppearance == .system && unifiedSettings.panelPalette == .ocean)
assert(unifiedSettings.notificationsEnabled && !unifiedSettings.antigravityAutoPoll)
assert(!unifiedSettings.desktopCardHidden && unifiedSettings.desktopCardMode == .floatingOrb)
assert(unifiedSettings.desktopCardSize == .medium && abs(unifiedSettings.desktopCardOpacity - 0.85) < 0.001)
assert(unifiedSettings.desktopCardRestoreOpacityOnHover && !unifiedSettings.desktopCardLocked)
assert(unifiedSettings.desktopOrbTriggerMode == .click && unifiedSettings.desktopOrbDisplayTarget == .auto)
assert(unifiedSettings.desktopAntigravityPool == .gemini)
menu.accountManagerWindow?.close()

let desktopContextMenu = menu.desktopCard.settingsMenu()
assert(desktopContextMenu.items.map(\.title) ==
       ["悬浮球", "贴合桌面", "常驻置顶", "", "小卡片", "中卡片", "", "悬浮球展开方式", "球面显示",
        "Antigravity 显示池", "不透明度", "锁定位置", "立即刷新", "隐藏"])
let mainTriggerMenu = desktopContextMenu.item(withTitle: "悬浮球展开方式")?.submenu
assert(mainTriggerMenu?.items.map(\.title) == ["点击展开", "悬停展开"])
assert(mainTriggerMenu?.item(withTitle: "点击展开")?.state == .on)
let mainOrbTarget = desktopContextMenu.item(withTitle: "球面显示")?.submenu
assert(mainOrbTarget?.items.map(\.title) == ["自动（双环同显）", "仅 Codex", "仅 Antigravity"])
assert(mainOrbTarget?.items.first?.state == .on)
let mainAntigravityPool = desktopContextMenu.item(withTitle: "Antigravity 显示池")?.submenu
assert(mainAntigravityPool?.items.map(\.title) == ["Gemini", "Claude", "自动取最低"])
assert(mainAntigravityPool?.items.map(\.state) == [.on, .off, .off])
let mainOpacityMenu = desktopContextMenu.item(withTitle: "不透明度")?.submenu
assert(mainOpacityMenu?.items.map(\.title) == ["100%", "85%", "70%", "55%", "40%", "", "悬停时恢复 100%"])
assert(mainOpacityMenu?.item(withTitle: "85%")?.state == .on)
assert(mainOpacityMenu?.item(withTitle: "悬停时恢复 100%")?.state == .on)

do {
    let name = "LimitArcDesktopCardChecks.\(UUID())"
    let prefs = UserDefaults(suiteName: name)!
    defer { prefs.removePersistentDomain(forName: name) }
    var tabs: [DesktopCardTab] = []
    var switched: [String] = []
    var refreshes = 0
    var statisticsClicks = 0
    var addAccountClicks = 0
    var visibleChanges = 0
    let outside = NSPoint(x: -50_000, y: -50_000)
    var pointer = outside
    let controller = DesktopCardController(preferences: prefs, refresh: { refreshes += 1 },
                                           switchAccount: { _, id in switched.append(id) },
                                           openStatistics: { statisticsClicks += 1 },
                                           openAccountManager: { addAccountClicks += 1 },
                                           visibleAccountsChanged: { visibleChanges += 1 },
                                           mouseLocation: { pointer }) { tabs.append($0) }
    assert(controller.mode == .floatingOrb && controller.size == .medium)
    assert(controller.orbTriggerMode == .click)
    assert(controller.orbDisplayTarget == .auto)
    assert(controller.antigravityPool == .gemini)
    assert(!DesktopOrbTriggerMode.isDrag(from: .zero, to: NSPoint(x: 3.99, y: 0)))
    assert(DesktopOrbTriggerMode.isDrag(from: .zero, to: NSPoint(x: 0, y: 4)))
    assert(controller.cardOpacity == 0.85 && controller.restoreOpacityOnHover)
    defer { controller.close() }

    func choose(_ title: String) {
        let item = controller.settingsMenu().item(withTitle: title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }

    func send(_ type: NSEvent.EventType, to panel: NSWindow, at point: NSPoint) {
        panel.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: panel.windowNumber, context: nil,
                                          eventNumber: 1, clickCount: 1, pressure: 1)!)
    }

    func click(_ point: NSPoint, on panel: NSWindow) {
        send(.leftMouseDown, to: panel, at: point)
        send(.leftMouseUp, to: panel, at: point)
    }

    func actionView(_ identifier: String, on panel: DesktopWidgetPanel) -> NSView? {
        func find(in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        return find(in: panel.host)
    }

    func actionPoint(_ identifier: String, on panel: DesktopWidgetPanel) -> NSPoint? {
        guard let control = actionView(identifier, on: panel) else { return nil }
        return control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
    }

    func drag(_ panel: NSWindow) {
        let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                            mouseCursorPosition: .zero, mouseButton: .left)!
        event.setIntegerValueField(.mouseEventDeltaX, value: 20)
        event.setIntegerValueField(.mouseEventDeltaY, value: 12)
        panel.sendEvent(NSEvent(cgEvent: event)!)
    }

    func hover(_ screenPoint: NSPoint, _ panel: DesktopWidgetPanel, entering: Bool) {
        pointer = screenPoint
        let event = NSEvent.enterExitEvent(with: entering ? .mouseEntered : .mouseExited, location: .zero,
                                          modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                          context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
        if entering { panel.tracking.mouseEntered(with: event) }
        else { panel.tracking.mouseExited(with: event) }
    }

    func checkOpacity(_ panel: NSWindow, _ expected: CGFloat) {
        waitForPopover { abs(panel.alphaValue - expected) < 0.005 }
    }

    func sendOpacityAction(_ title: String, in menu: NSMenu) {
        let item = menu.item(withTitle: title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }

    choose("贴合桌面")
    let panel = NSApp.windows.first { $0.identifier?.rawValue == "limitarc-desktop-card" } as! DesktopWidgetPanel
    assert(panel.isVisible && panel.frame.size == NSSize(width: 480, height: 212))
    assert(!panel.canBecomeKey && !panel.canBecomeMain)
    assert(panel.allowsToolTipsWhenApplicationIsInactive)
    assert(panel.level == DesktopCardMode.desktop.level && panel.level.rawValue < 0)
    assert(panel.collectionBehavior.contains([.canJoinAllSpaces, .stationary, .ignoresCycle]))
    assert(panel.tracking.blendingMode == .behindWindow)
    assert(panel.tracking.layer?.cornerRadius == 28 && panel.tracking.layer?.cornerCurve == .continuous)
    assert(!panel.isOpaque && panel.backgroundColor == .clear && !panel.hasShadow)
    assert(!panel.host.isOpaque && panel.host.layer?.backgroundColor?.alpha == 0)
    assert(panel.tracking.layer?.masksToBounds == true)
    let mask = panel.tracking.maskImage!
    let maskPixels = NSBitmapImageRep(data: mask.tiffRepresentation!)!
    for x in [0, maskPixels.pixelsWide - 1] {
        for y in [0, maskPixels.pixelsHigh - 1] {
            assert(maskPixels.colorAt(x: x, y: y)?.alphaComponent == 0)
        }
    }
    assert(maskPixels.colorAt(x: maskPixels.pixelsWide / 2, y: maskPixels.pixelsHigh / 2)?.alphaComponent == 1)
    assert(actionPoint("desktop-card-monitor", on: panel) == nil)
    click(actionPoint("desktop-card-add-accounts", on: panel)!, on: panel)
    assert(addAccountClicks == 1)
    checkOpacity(panel, 0.85)
    let settingsOpacity = controller.settingsMenu().item(withTitle: "不透明度")!.submenu!
    let rightClickMenu = panel.makeMenu()!
    let rightClickOpacity = rightClickMenu.item(withTitle: "不透明度")!.submenu!
    sendOpacityAction("70%", in: settingsOpacity)
    checkOpacity(panel, 0.70)
    assert(prefs.double(forKey: "cardOpacity") == 0.70)
    assert(rightClickOpacity.item(withTitle: "70%")?.state == .on && rightClickOpacity.item(withTitle: "85%")?.state == .off)
    hover(NSPoint(x: panel.frame.midX, y: panel.frame.midY), panel, entering: true)
    checkOpacity(panel, 1)
    controller.menuWillOpen(rightClickMenu)
    hover(outside, panel, entering: false)
    checkOpacity(panel, 1)
    controller.menuDidClose(rightClickMenu)
    checkOpacity(panel, 0.70)

    click(NSPoint(x: 70, y: 60), on: panel)
    click(NSPoint(x: 290, y: 60), on: panel)
    click(NSPoint(x: 70, y: 190), on: panel)
    assert(tabs == [.overview, .overview, .overview])
    choose("常驻置顶")
    assert(panel.isVisible && panel.level == .floating)
    checkOpacity(panel, 0.70)
    sendOpacityAction("悬停时恢复 100%", in: rightClickOpacity)
    assert(settingsOpacity.item(withTitle: "悬停时恢复 100%")?.state == .off)
    hover(NSPoint(x: panel.frame.midX, y: panel.frame.midY), panel, entering: true)
    checkOpacity(panel, 0.70)
    let dragPoint = NSPoint(x: 80, y: 70)
    send(.leftMouseDown, to: panel, at: dragPoint)
    drag(panel)
    hover(outside, panel, entering: false)
    checkOpacity(panel, 1)
    send(.leftMouseUp, to: panel, at: dragPoint)
    checkOpacity(panel, 0.70)
    sendOpacityAction("悬停时恢复 100%", in: settingsOpacity)
    choose("小卡片")
    assert(panel.isVisible && panel.frame.size == NSSize(width: 240, height: 212))
    assert(panel.tracking.maskImage === mask)

    var snapshot = DesktopCardSnapshot.empty
    snapshot.codexAccounts = [.init(id: "other", name: "备用账号", providerIcon: nil, isCurrent: false,
                                    fiveHourPercent: 45, weeklyPercent: 30)]
    controller.update(snapshot)
    choose("中卡片")
    panel.contentView?.layoutSubtreeIfNeeded()
    click(actionPoint("desktop-card-codex-other", on: panel)!, on: panel)
    click(NSPoint(x: 70, y: 24), on: panel)
    assert(statisticsClicks == 0)
    snapshot.monitoredRoute = .init(title: "Test gateway", connected: true, statusText: "已连通", checkedTimeText: "19:25")
    controller.update(snapshot)
    click(actionPoint("desktop-card-monitor", on: panel)!, on: panel)
    assert(switched == ["other"] && statisticsClicks == 1)
    switched.removeAll()
    choose("小卡片")
    choose("悬浮球")
    let orb = NSApp.windows.first { $0.identifier?.rawValue == "limitarc-desktop-orb" } as! DesktopWidgetPanel
    assert(orb.isVisible && orb.frame.size == NSSize(width: 52, height: 52) && orb.level == .floating)
    assert(DesktopOrbLayout.single.bodySize == NSSize(width: 44, height: 44))
    assert(orb.tracking.maskImage?.size == NSSize(width: 52, height: 52) && !orb.hasShadow)
    assert(orb.styleMask.contains(.nonactivatingPanel) && !orb.hidesOnDeactivate)
    assert(orb.tracking.trackingAreas.contains { $0.options.contains([.mouseEnteredAndExited, .activeAlways, .inVisibleRect]) })
    assert(!panel.isVisible)
    checkOpacity(orb, 0.70)

    let orbCenter = NSPoint(x: orb.frame.midX, y: orb.frame.midY)
    let point = NSPoint(x: 20, y: 20)
    let mainTriggers = controller.settingsMenu().item(withTitle: "悬浮球展开方式")!.submenu!
    let orbMenu = orb.makeMenu()!
    let orbTriggers = orbMenu.item(withTitle: "悬浮球展开方式")!.submenu!
    let mainTargets = controller.settingsMenu().item(withTitle: "球面显示")!.submenu!
    let orbTargets = orbMenu.item(withTitle: "球面显示")!.submenu!
    let orbPools = orbMenu.item(withTitle: "Antigravity 显示池")!.submenu!
    let mainPools = controller.settingsMenu().item(withTitle: "Antigravity 显示池")!.submenu!
    func choosePool(_ pool: DesktopAntigravityPool, in submenu: NSMenu) {
        let item = submenu.item(withTitle: pool.title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    func chooseOrbTarget(_ mode: DesktopOrbDisplayTarget, in submenu: NSMenu) {
        let item = submenu.item(withTitle: mode.title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    let spectaclesBounds = CGRect(x: 0, y: 0, width: 98, height: 44)
    let outline = SpectaclesOrbShape().path(in: spectaclesBounds)
    assert(abs(outline.boundingRect.width - 98) < 0.01 && abs(outline.boundingRect.height - 44) < 0.01)
    assert(outline.contains(CGPoint(x: 22, y: 22)) && outline.contains(CGPoint(x: 76, y: 22)))
    assert(!outline.contains(CGPoint(x: 49, y: 8)) && outline.contains(CGPoint(x: 49, y: 9)))
    assert(outline.contains(CGPoint(x: 49, y: 39)) && !outline.contains(CGPoint(x: 49, y: 40)))
    assert(outline.contains(CGPoint(x: 43.75, y: 31)) && outline.contains(CGPoint(x: 54.25, y: 31)))
    var orbSnapshot = snapshot
    orbSnapshot.codexAccounts.append(.init(id: "active-codex", name: "土", providerIcon: nil, isCurrent: true,
                                          fiveHourPercent: 54, weeklyPercent: 75, isSavedOAuth: true))
    orbSnapshot.antigravityAccounts = [.init(id: "active-agy", name: "美", providerIcon: nil, isCurrent: true,
                                            gemini5h: 90, geminiWeekly: 83, claude5h: 100, claudeWeekly: 13)]
    let sampleClock = Calendar.current.date(bySettingHour: 7, minute: 33, second: 0, of: Date())!
    let orbSources = orbSnapshot.orbCandidates.map { source in
        var source = source
        source.updatedAt = sampleClock
        source.isCached = source.pool == .claude
        return source
    }
    let bothSaved = orbSnapshot
    controller.update(orbSnapshot, orbCandidates: orbSources)
    assert(controller.orbPresentation.lenses.map { $0.candidate?.pool } == [.codex, .gemini])
    let dualFrame = orb.frame
    assert(dualFrame.size == NSSize(width: 106, height: 52) && orb.tracking.maskImage?.size == dualFrame.size && !orb.hasShadow)
    let codexTooltip = "Codex · 土 · 5h 54% / 周 75% · 07:33"
    let geminiTooltip = "Antigravity · 美 (Gemini) · 5h 90% / 周 83% · 07:33"
    let agyTooltip = "Antigravity · 美 (Claude) · 5h 100% / 周 13% · 缓存 07:33"
    assert(orb.host.toolTip == codexTooltip + "\n" + geminiTooltip)
    assert(orbPools.item(withTitle: DesktopAntigravityPool.gemini.title)?.state == .on)
    choosePool(.claude, in: orbPools)
    assert(mainPools.item(withTitle: DesktopAntigravityPool.claude.title)?.state == .on)
    assert(DesktopCardController(preferences: prefs) { _ in }.antigravityPool == .claude)
    choosePool(.auto, in: mainPools)
    assert(orb.host.toolTip == codexTooltip + "\n" + agyTooltip)
    try savePopoverPreview(orb.contentView!, as: "Orb-Spectacles-Light")
    let originalOrbAppearance = orb.appearance
    orb.appearance = NSAppearance(named: .darkAqua)
    try savePopoverPreview(orb.contentView!, as: "Orb-Spectacles-Dark", appearance: .darkAqua)
    orb.appearance = originalOrbAppearance
    orbSnapshot.isAPIRouteActive = true
    controller.update(orbSnapshot, orbCandidates: orbSources)
    assert(orb.frame == dualFrame && !controller.orbPresentation.lenses[0].hasQuota)
    assert(orb.host.toolTip == "Codex · 外部 API\n" + agyTooltip)
    try savePopoverPreview(orb.contentView!, as: "Orb-Spectacles-API-Light")
    chooseOrbTarget(.codex, in: orbTargets)
    assert(prefs.string(forKey: "orbDisplayTarget") == "codex")
    assert(mainTargets.item(withTitle: DesktopOrbDisplayTarget.codex.title)?.state == .on)
    assert(orb.frame.size == NSSize(width: 52, height: 52) && orb.frame.midX == dualFrame.midX)
    assert(!controller.orbPresentation.lenses[0].hasQuota && orb.host.toolTip == "Codex · 外部 API")
    chooseOrbTarget(.antigravity, in: mainTargets)
    assert(controller.orbPresentation.lenses[0].quota == .init(fiveHour: 100, weekly: 13))
    assert(orb.host.toolTip == agyTooltip)
    try savePopoverPreview(orb.contentView!, as: "Orb-Single-Light")
    assert(orbTargets.item(withTitle: DesktopOrbDisplayTarget.antigravity.title)?.state == .on)
    assert(DesktopCardController(preferences: prefs) { _ in }.orbDisplayTarget == .antigravity)
    orbSnapshot.antigravityAccounts.removeAll()
    controller.update(orbSnapshot)
    assert(!controller.orbPresentation.lenses[0].hasQuota && orb.host.toolTip == "Antigravity · 未确认当前 Google 账号或正在切换")
    chooseOrbTarget(.auto, in: orbTargets)
    assert(prefs.string(forKey: "orbDisplayTarget") == "auto")
    choosePool(.gemini, in: orbPools)
    if let visible = orb.screen?.visibleFrame {
        let startFrame = orb.frame
        orb.setFrameOrigin(NSPoint(x: visible.maxX - orb.frame.width, y: orb.frame.minY))
        controller.update(bothSaved)
        assert(orb.orbLayout == .spectacles && visible.contains(orb.frame) && abs(orb.frame.maxX - visible.maxX) < 1)
        var removedCodex = bothSaved
        removedCodex.codexAccounts.removeAll()
        controller.update(removedCodex)
        assert(orb.orbLayout == .single && visible.contains(orb.frame))
        orb.setFrame(startFrame, display: true)
    }
    controller.update(snapshot)
    func chooseTrigger(_ title: String, in menu: NSMenu) {
        let item = menu.item(withTitle: title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }

    hover(orbCenter, orb, entering: true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
    assert(!panel.isVisible && !controller.isMonitoringOutsideClicks)
    send(.leftMouseDown, to: orb, at: point)
    send(.leftMouseUp, to: orb, at: NSPoint(x: 23.5, y: 20))
    assert(panel.isVisible && controller.isMonitoringOutsideClicks && !controller.orbPinned)
    hover(outside, orb, entering: false)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.34))
    assert(panel.isVisible)
    controller.handleOutsideClick(at: NSPoint(x: panel.frame.midX, y: panel.frame.midY))
    controller.menuWillOpen(orbMenu)
    controller.handleOutsideClick(at: outside)
    assert(panel.isVisible)
    controller.menuDidClose(orbMenu)
    controller.handleOutsideClick(at: outside)
    assert(!panel.isVisible && !controller.isMonitoringOutsideClicks)
    click(point, on: orb)
    click(point, on: orb)
    assert(!panel.isVisible && !controller.isMonitoringOutsideClicks)

    chooseTrigger("悬停展开", in: orbTriggers)
    assert(prefs.string(forKey: "orbTriggerMode") == "hover")
    assert(mainTriggers.item(withTitle: "悬停展开")?.state == .on)
    assert(orbTriggers.item(withTitle: "点击展开")?.state == .off)
    click(point, on: orb)
    assert(panel.isVisible && controller.orbPinned && controller.isMonitoringOutsideClicks)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.34))
    assert(panel.isVisible)
    controller.handleOutsideClick(at: outside)
    assert(!panel.isVisible && !controller.orbPinned && !controller.isMonitoringOutsideClicks)
    hover(orbCenter, orb, entering: true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
    assert(!panel.isVisible)
    waitForPopover { panel.isVisible }
    assert(!controller.orbPinned && !controller.isMonitoringOutsideClicks)
    click(point, on: orb)
    assert(panel.isVisible && controller.orbPinned)
    click(point, on: orb)
    assert(!panel.isVisible && !controller.orbPinned)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
    assert(!panel.isVisible)
    hover(outside, orb, entering: false)
    hover(orbCenter, orb, entering: true)
    waitForPopover { panel.isVisible }
    checkOpacity(orb, 1)
    checkOpacity(panel, 1)
    assert(panel.frame.size == NSSize(width: 240, height: 212))
    assert(panel.level == .floating && panel.usesNativeClicks)
    do {
        let input = NativeMenuInput(identifier: "limitarc-desktop-account-menu", selection: "备用账号") { menu in
            assert(menu.items.map(\.title) == ["备用账号"])
        }
        defer { input.stop() }
        hover(NSPoint(x: panel.frame.midX, y: panel.frame.midY), panel, entering: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        click(actionPoint("desktop-card-small-codex", on: panel)!, on: panel)
        assert(input.opened && !input.timedOut)
        assert(switched == ["other"])
        switched.removeAll()
    }
    choose("中卡片")
    assert(panel.frame.size == NSSize(width: 480, height: 212))
    let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
    hover(outside, orb, entering: false)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.10))
    hover(center, panel, entering: true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
    assert(panel.isVisible)
    checkOpacity(orb, 0.70)
    sendOpacityAction("100%", in: settingsOpacity)
    checkOpacity(orb, 0.85)
    checkOpacity(panel, 1)
    sendOpacityAction("悬停时恢复 100%", in: settingsOpacity)

    panel.contentView?.layoutSubtreeIfNeeded()
    click(NSPoint(x: 70, y: 186), on: panel)
    click(actionPoint("desktop-card-codex-other", on: panel)!, on: panel)
    click(actionPoint("desktop-card-monitor", on: panel)!, on: panel)
    assert(tabs.last == .overview && switched == ["other"] && statisticsClicks == 2)

    var pagedSnapshot = snapshot
    for index in 0..<5 {
        pagedSnapshot.codexAccounts.append(.init(id: "codex-\(index)", name: "样例 \(index)", providerIcon: nil,
                                                 isCurrent: index == 4, fiveHourPercent: nil, weeklyPercent: 0))
    }
    pagedSnapshot.antigravityAccounts = [
        .init(id: "current", name: "当前 CLI", providerIcon: nil, isCurrent: true, gemini5h: 75, geminiWeekly: nil,
              claude5h: nil, claudeWeekly: 13),
    ]
    let gaugeEmail = "current@example.invalid"
    controller.update(pagedSnapshot, antigravityEmail: gaugeEmail)
    for pool in ["gemini", "claude"] {
        let region = actionView("desktop-card-antigravity-\(pool)", on: panel)
        assert(region?.toolTip?.components(separatedBy: "\n").first == gaugeEmail)
    }
    choose("小卡片")
    assert(actionView("desktop-card-small-antigravity", on: panel)?.toolTip == gaugeEmail)
    controller.update(pagedSnapshot)
    assert(actionView("desktop-card-small-antigravity", on: panel)?.toolTip == nil)
    choose("中卡片")
    assert(controller.visiblePage.codex.map(\.id) == ["other", "codex-4"])
    assert(controller.visiblePage.antigravityPools.map(\.id) == ["gemini", "claude"])
    assert(actionPoint("desktop-card-antigravity-pool", on: panel) == nil)
    assert(actionPoint("desktop-card-antigravity-gemini", on: panel) != nil)
    let claudeGaugePoint = actionPoint("desktop-card-antigravity-claude", on: panel)!
    let tabsBeforeAgyClick = tabs
    click(claudeGaugePoint, on: panel)
    assert(tabs == tabsBeforeAgyClick + [.antigravity])
    let poolMenu = controller.settingsMenu().item(withTitle: "Antigravity 显示池")!.submenu!
    func choosePool(_ title: String) {
        let item = poolMenu.item(withTitle: title)!
        assert(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    choosePool("Claude")
    assert(controller.antigravityPool == .claude && controller.orbPresentation.lenses.last?.quota.weekly == 13)
    choosePool("自动取最低")
    assert(controller.antigravityPool == .auto && controller.orbPresentation.lenses.last?.quota.weekly == 13)
    choosePool("Gemini")
    assert(controller.antigravityPool == .gemini && controller.orbPresentation.lenses.last?.quota.fiveHour == 75)
    try savePopoverPreview(panel.contentView!, as: "Medium-Dual-Pool-Light")
    try savePopoverPreview(panel.contentView!, as: "Medium-Dual-Pool-Dark", appearance: .darkAqua)
    let keyWindow = NSApp.keyWindow
    let wasActive = NSApp.isActive
    let tabsBeforePaging = tabs
    let beforePaging = visibleChanges
    let next = actionPoint("desktop-card-next-page", on: panel)!
    hover(panel.convertPoint(toScreen: next), panel, entering: true)
    click(next, on: panel)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.34))
    assert(panel.isVisible && controller.pageIndex == 1 && NSApp.keyWindow === keyWindow && NSApp.isActive == wasActive)
    assert(controller.visiblePage.codex.map(\.id) == ["codex-0", "codex-1", "codex-2", "codex-3"])
    assert(controller.visiblePage.antigravityPools.isEmpty && visibleChanges == beforePaging + 1 && tabs == tabsBeforePaging)
    controller.update(snapshot)
    assert(controller.pageIndex == 0 && controller.visiblePage.codex.map(\.id) == ["other"])

    let zeroPath = QuotaArc(radius: 33, sweep: 190 * DesktopCardQuota.arcFraction(0.2))
    let lowPath = QuotaArc(radius: 33, sweep: 190 * DesktopCardQuota.arcFraction(1))
    assert(zeroPath.path(in: CGRect(x: 0, y: 0, width: 104, height: 104)).isEmpty)
    assert(!lowPath.path(in: CGRect(x: 0, y: 0, width: 104, height: 104)).isEmpty)
    assert(ConcentricSemiGaugeSize.medium.innerRadius == 33 && ConcentricSemiGaugeSize.medium.hollowDiameter == 55)
    assert(ConcentricSemiGaugeSize.small.innerRadius == 31.75 && ConcentricSemiGaugeSize.small.hollowDiameter == 53)

    hover(outside, panel, entering: false)
    let contextMenu = orb.makeMenu()!
    controller.menuWillOpen(contextMenu)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
    assert(panel.isVisible)
    controller.menuDidClose(contextMenu)
    waitForPopover { !panel.isVisible }

    hover(orbCenter, orb, entering: true)
    send(.leftMouseDown, to: orb, at: point)
    let initial = orb.frame.origin
    send(.leftMouseDragged, to: orb, at: NSPoint(x: 40, y: 8))
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.28))
    assert(!panel.isVisible && orb.frame.origin == NSPoint(x: initial.x + 20, y: initial.y - 12))
    pointer = orb.convertPoint(toScreen: point)
    send(.leftMouseUp, to: orb, at: point)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.32))
    assert(!panel.isVisible && prefs.string(forKey: "desktopOrbPosition") != nil)
    let moved = orb.frame
    choose("锁定位置")
    send(.leftMouseDown, to: orb, at: point)
    send(.leftMouseUp, to: orb, at: NSPoint(x: 24, y: 20))
    assert(orb.frame == moved && !panel.isVisible)
    click(point, on: orb)
    assert(panel.isVisible && controller.orbPinned)
    choose("立即刷新")
    assert(refreshes == 1)
    choose("隐藏")
    assert(!orb.isVisible && !panel.isVisible)
    assert(!controller.isMonitoringOutsideClicks)
    let reopened = DesktopCardController(preferences: prefs) { _ in }
    assert(reopened.mode == .floatingOrb && reopened.size == .medium && reopened.isHidden && reopened.isLocked)
    assert(reopened.cardOpacity == 1 && !reopened.restoreOpacityOnHover)
    assert(reopened.orbTriggerMode == .hover)
    hover(outside, orb, entering: false)
    choose("悬浮球")
    assert(orb.isVisible && orb.frame == moved)

    let legacy = "LimitArcLegacyCardChecks.\(UUID())"
    let oldPrefs = UserDefaults(suiteName: legacy)!
    defer { oldPrefs.removePersistentDomain(forName: legacy) }
    oldPrefs.set("small", forKey: "desktopCardMode")
    let migrated = DesktopCardController(preferences: oldPrefs) { _ in }
    assert(migrated.mode == .floatingOrb && migrated.size == .small)
    let boundsMenu = migrated.settingsMenu().item(withTitle: "不透明度")!.submenu!
    let boundsItem = boundsMenu.item(withTitle: "40%")!
    for (input, expected) in [(-0.5, 0.35), (1.5, 1), (Double.nan, 0.85)] {
        oldPrefs.set(input, forKey: "cardOpacity")
        assert(DesktopCardController(preferences: oldPrefs) { _ in }.cardOpacity == expected)
        boundsItem.representedObject = input
        sendOpacityAction("40%", in: boundsMenu)
        assert(migrated.cardOpacity == expected && oldPrefs.double(forKey: "cardOpacity") == expected)
    }
    print("Desktop card checks passed: layers, opacity, menu sync, hover timing, account actions, drag and preferences.")

}

// Verify bidirectional sync across all 5 unified settings sections
do {
    menu.openSettings()
    unifiedSettings.onSetDesktopCardMode?(.floatingCard)
    assert(menu.desktopCard.mode == .floatingCard && unifiedSettings.desktopCardMode == .floatingCard)
    unifiedSettings.onSetDesktopCardSize?(.small)
    assert(menu.desktopCard.size == .small && unifiedSettings.desktopCardSize == .small)
    unifiedSettings.onSetDesktopCardOpacity?(0.70)
    assert(abs(menu.desktopCard.cardOpacity - 0.70) < 0.001 && abs(unifiedSettings.desktopCardOpacity - 0.70) < 0.001)
    unifiedSettings.onSetDesktopCardLocked?(true)
    assert(menu.desktopCard.isLocked && unifiedSettings.desktopCardLocked)
    unifiedSettings.onSetDesktopCardHidden?(true)
    assert(menu.desktopCard.isHidden && unifiedSettings.desktopCardHidden && menu.panelModel.data.desktopCardHidden)
    unifiedSettings.onSetDesktopCardMode?(.floatingOrb)
    unifiedSettings.onSetDesktopCardSize?(.medium)
    unifiedSettings.onSetDesktopCardOpacity?(0.85)
    unifiedSettings.onSetDesktopCardLocked?(false)
    assert(!menu.desktopCard.isHidden && menu.desktopCard.mode == .floatingOrb && !menu.panelModel.data.desktopCardHidden)
    menu.desktopCard.close()

    unifiedSettings.onSetNotificationsEnabled?(false)
    assert(!menu.notificationManager.settings.enabled && !unifiedSettings.notificationsEnabled)
    unifiedSettings.onSetNotificationsEnabled?(true)
    assert(menu.notificationManager.settings.enabled && unifiedSettings.notificationsEnabled)

    menu.openSettings(section: .wake)
    assert(unifiedSettings.selectedSection == .wake)
    menu.openAccountManager()
    assert(unifiedSettings.selectedSection == .accounts)
    menu.openSettings()
    assert(unifiedSettings.selectedSection == .accounts, "Reopening settings remembers the last selected section")
    for section in AccountManagerModel.SettingsSection.allCases {
        unifiedSettings.selectedSection = section
        menu.accountManagerWindow?.contentView?.layoutSubtreeIfNeeded()
    }
    unifiedSettings.selectedSection = .general
    menu.accountManagerWindow?.close()
    print("Unified 5-section settings checks passed: general, accounts, desktop card, wake, and notifications.")
}

do {
    assert(unifiedSettings.panelAppearance == .system && unifiedSettings.panelPalette == .ocean)
    let fixture = PopoverFixture(host: menu.panelHost)
    defer { fixture.close() }

    unifiedSettings.onSetPanelAppearance?(.dark)
    waitForPopover { fixture.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    unifiedSettings.onSetPanelPalette?(.graphite)
    assert(menu.panelModel.palette == .graphite && unifiedSettings.panelPalette == .graphite)
    let reopened = MenuApp(antigravityProvider: GoogleAntigravityQuotaProvider(reader: { .init(groups: []) }), preferences: testPreferences)
    assert(reopened.panelAppearance == .dark && reopened.panelModel.palette == .graphite)
    assert(reopened.popover.appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    unifiedSettings.onSetPanelAppearance?(.light)
    waitForPopover { fixture.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
    unifiedSettings.onSetPanelAppearance?(.system)
    unifiedSettings.onSetPanelPalette?(.ocean)
    assert(menu.popover.appearance == nil && menu.panelModel.palette == .ocean)
    let originalAppearance = app.appearance
    defer { app.appearance = originalAppearance }
    app.appearance = NSAppearance(named: .darkAqua)
    waitForPopover { fixture.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    app.appearance = NSAppearance(named: .aqua)
    waitForPopover { fixture.view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }
}

for tile in PopoverTile.allCases {
    menu.panelModel.select(tile)
    menu.syncAccountManagerModel()
    assert(unifiedSettings.panelPalette == .ocean)
}
menu.panelModel.select(.codex)
let apiForm = menu.apiConnectionAlert()
do {
    func warning(_ replacing: Bool, _ status: APIConnectionPreview.TaskStatus) -> String? {
        let preview = APIConnectionPreview(url: "https://example.invalid/v1", replacing: replacing,
                                           revision: "fixture", taskStatus: status)
        assert(preview.needsTaskConfirmation == (status == .active || status == .unknown))
        return preview.warning
    }
    assert(warning(false, .idle) == nil)
    assert(warning(true, .idle)?.contains("原密钥") == true)
    assert(warning(false, .active)?.contains("正在执行任务") == true)
    assert(warning(true, .active)?.contains("原密钥") == true)
    assert(warning(false, .unknown)?.contains("无法确认") == true)
}
assert(apiForm.url.isEditable && apiForm.key.isEditable && apiForm.url.nextKeyView === apiForm.key)
assert(apiForm.key.nextKeyView === apiForm.name && apiForm.name.isEditable)
assert(apiForm.alert.buttons.first?.title == "保存并切换")
let apiSelectionJSON = """
{"currentName":"api-1","currentEmail":null,"currentIsAPI":true,"currentMessage":"正在使用 API：gateway.example"}
"""
let apiSelection = try! JSONDecoder().decode(AccountSelection.self, from: Data(apiSelectionJSON.utf8))
assert(apiSelection.currentName == "api-1" && apiSelection.currentIsAPI == true && apiSelection.quota == nil)
let chatGPTSelectionJSON = """
{"currentName":"a","currentEmail":"a@example.com","currentIsAPI":false,"currentMessage":"跟随运行中的 Codex账户","quota":{"windows":[],"updatedAt":null,"error":"","stale":true}}
"""
let chatGPTSelection = try! JSONDecoder().decode(AccountSelection.self, from: Data(chatGPTSelectionJSON.utf8))
assert(chatGPTSelection.currentName == "a" && chatGPTSelection.currentIsAPI == false && chatGPTSelection.quota?.stale == true)
menu.installEditMenu()
let editMenu = app.mainMenu!.item(withTitle: "编辑")!.submenu!
assert(editMenu.items.contains { $0.keyEquivalent == "v" && $0.action == #selector(NSText.paste(_:)) && $0.target == nil })
assert(editMenu.items.contains { $0.keyEquivalent == "c" && $0.action == #selector(NSText.copy(_:)) && $0.target == nil })
do {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    apiForm.alert.layout()
    let session = app.beginModalSession(for: apiForm.alert.window)
    defer {
        app.endModalSession(session)
        apiForm.alert.window.orderOut(nil)
    }
    for (field, fixture) in [(apiForm.url, "https://gateway.example/v1"), (apiForm.key, "fixture-api-key")] {
        assert(apiForm.alert.window.makeFirstResponder(field))
        let editor = field.currentEditor() as! NSTextView
        pasteboard.clearContents()
        assert(pasteboard.setString(fixture, forType: .string))
        assert(editor.readSelection(from: pasteboard, type: .string))
        assert(field.stringValue == fixture)
        let selectAll = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                        timestamp: 0, windowNumber: apiForm.alert.window.windowNumber,
                                        context: nil, characters: "a", charactersIgnoringModifiers: "a",
                                        isARepeat: false, keyCode: 0)!
        app.sendEvent(selectAll)
        assert(editor.selectedRange() == NSRange(location: 0, length: fixture.utf16.count))
    }
}

let emerald = menu.snapshot.apiConnections![0]
menu.syncAccountManagerModel()
assert(!unifiedSettings.monitoredRouteID.isEmpty)
let apiDetails = menu.apiDetailsAlert(emerald)
assert(!apiDetails.address.isEditable && apiDetails.address.isSelectable)
assert(menu.reapplyAPIAlert(emerald).buttons.count == 2)

menu.snapshot.cards[0].active = false
menu.snapshot.cards[1].active = false
menu.syncAccountManagerModel()
assert(!unifiedSettings.canRunManualCodexWake)
menu.snapshot.cards[0].active = true
menu.syncAccountManagerModel()
assert(unifiedSettings.canRunManualCodexWake)
menu.waking = true
menu.render()
menu.refreshQuota()
assert(!menu.panelModel.data.canRefresh(.codex) && !menu.refreshingQuota)
menu.waking = false
menu.render()
assert(menu.panelModel.data.canRefresh(.codex))
// Retry is offered only by task details, and cannot be triggered before eligibility checks.
for allowed in [false, true] {
    let preview = WakeActionPreview(title: "06:00 早间唤醒", time: "06:00", token: "retry-context", canRun: allowed, showAction: true, details: "执行失败\n网络错误\n5 小时额度核验")
    let alert = menu.wakePreviewAlert(preview)
    assert(alert.messageText == "06:00 早间唤醒")
    assert(alert.buttons.count == 2 && alert.buttons[0].title == "关闭")
    assert(alert.buttons[1].title == "重试唤醒" && alert.buttons[1].isEnabled == allowed)
    assert(alert.accessoryView is NSScrollView)
    alert.layout()
    assert(alert.buttons[1].isEnabled == allowed && alert.buttons[1].keyEquivalent.isEmpty)
    let detailBounds = alert.window.contentView!.bounds
    assert(alert.buttons.allSatisfy { detailBounds.contains($0.convert($0.bounds, to: alert.window.contentView)) })
    assert(alert.accessoryView!.bounds.width == 600)

}
let successPreview = WakeActionPreview(title: "06:00 早间唤醒", time: "06:00", token: "done", canRun: false, showAction: false, details: "已执行")
assert(menu.wakePreviewAlert(successPreview).buttons.count == 1)
let manualPreview = WakeActionPreview(title: "手动运行唤醒", time: nil, token: "manual-context", canRun: true, showAction: true, details: "服务端额度可用；请求成功不代表重开窗口")
assert(menu.wakePreviewAlert(manualPreview).buttons[1].title == "运行一次")
let longWakeJSON = #"{"title":"wake","token":"synthetic","canRun":true,"showAction":true,"details":"","executionBudgetSeconds":1440}"#
let longWakePreview = try! JSONDecoder().decode(WakeActionPreview.self, from: Data(longWakeJSON.utf8))
assert(longWakePreview.executionTimeout == 1480 && manualPreview.executionTimeout == 400)
let resetTestNow = Date().timeIntervalSince1970
let firstReset = BankedResetCard(resetType: "Full reset", coveredLimits: ["Weekly", "5 hr"],
                                expiresAt: resetTestNow + 600, expiryKnown: true)
let secondReset = BankedResetCard(resetType: "Full reset", coveredLimits: ["Weekly", "5 hr"],
                                 expiresAt: resetTestNow + 7200, expiryKnown: true)
let twoResets = BankedResetSnapshot(accountID: "outlook", availableCount: 2, lastFetchedAt: resetTestNow,
                                   fetchStatus: "success", cards: [firstReset, secondReset])
let noResets = BankedResetSnapshot(accountID: "gmail", availableCount: 0, lastFetchedAt: resetTestNow,
                                  fetchStatus: "success", cards: [])
assert(twoResets.currentCount(at: resetTestNow + 601) == 1)
assert(twoResets.currentCount(at: resetTestNow + 7200) == 0)
let nearest = twoResets.nextExpiry(at: resetTestNow)
assert(nearest?.timestamp == firstReset.expiresAt && nearest?.badgeColor == PopoverStatusColor.critical && nearest?.daysLabel == "不足 1 天")
assert(twoResets.nextExpiry(at: resetTestNow + 601)?.timestamp == secondReset.expiresAt)
assert(twoResets.nextExpiry(at: resetTestNow + 7200) == nil)
let secondsPerDay = 86_400.0
let laterExpiry = resetTestNow + 19.5 * secondsPerDay
let laterCard = BankedResetCard(resetType: "Full reset", coveredLimits: ["Weekly", "5 hr"],
                                expiresAt: laterExpiry, expiryKnown: true)
let laterReset = BankedResetSnapshot(accountID: "outlook", availableCount: 1, lastFetchedAt: resetTestNow,
                                     fetchStatus: "success", cards: [laterCard])
let expiryThresholds: [(Double, String, NSColor)] = [
    (14 * secondsPerDay + 1, "15 天", PopoverStatusColor.healthy),
    (14 * secondsPerDay, "14 天", PopoverStatusColor.caution),
    (7 * secondsPerDay + 1, "8 天", PopoverStatusColor.caution),
    (7 * secondsPerDay, "7 天", PopoverStatusColor.critical),
    (secondsPerDay, "1 天", PopoverStatusColor.critical),
    (secondsPerDay - 1, "不足 1 天", PopoverStatusColor.critical),
]
for (remaining, label, color) in expiryThresholds {
    let expiry = laterReset.nextExpiry(at: laterExpiry - remaining)
    assert(expiry?.daysLabel == label && expiry?.badgeColor == color)
}
assert(noResets.nextExpiry(at: resetTestNow) == nil)
assert(noResets.badgeTitle(at: resetTestNow) == "0")
assert(noResets.balanceLabel(at: resetTestNow) == "0 张可用")
assert(twoResets.badgeTitle(at: resetTestNow + 7200) == "0")
let expiry = ISO8601DateFormatter().date(from: "2026-12-12T20:22:00Z")!.timeIntervalSince1970
assert(BankedResetDetails.timestamp(expiry, timeZone: TimeZone(identifier: "America/Chicago")!) == "12 月 12 日 14:22")
assert(BankedResetDetails.timestamp(expiry, timeZone: TimeZone(identifier: "Asia/Tokyo")!) == "12 月 13 日 05:22")
let singleReset = BankedResetSnapshot(accountID: "outlook", availableCount: 1, lastFetchedAt: resetTestNow,
                                      fetchStatus: "success", cards: [firstReset])
func resetDetailsSize(_ snapshot: BankedResetSnapshot, use: (() -> Void)? = nil) -> NSSize {
    NSHostingView(rootView: BankedResetDetails(plan: "Plus", snapshot: snapshot, openOfficialUsage: {}, useReset: use)
        .padding(.horizontal, 18).padding(.vertical, 12).frame(width: 368)).fittingSize
}
let singleSize = resetDetailsSize(singleReset, use: {})
assert(singleSize.width == 368 && (115...165).contains(singleSize.height), "Single card size: \(singleSize)")
let cachedZero = BankedResetSnapshot(accountID: "gmail", availableCount: 0, lastFetchedAt: resetTestNow,
                                     fetchStatus: "failed", cards: [])
assert(cachedZero.currentCount(at: resetTestNow) == nil)
assert(cachedZero.balanceLabel(at: resetTestNow) == "0 张可用" && cachedZero.badgeTitle(at: resetTestNow) == "0")
let emptySize = resetDetailsSize(cachedZero, use: {})
assert(emptySize.width == singleSize.width && (singleSize.height - 30...singleSize.height).contains(emptySize.height), "Empty card size: \(emptySize)")
let manyResets = BankedResetSnapshot(accountID: "outlook", availableCount: 8, lastFetchedAt: resetTestNow,
                                     fetchStatus: "success", cards: Array(repeating: firstReset, count: 8))
let manySize = resetDetailsSize(manyResets)
assert(manySize.height <= 290 && manySize.height > singleSize.height)
var pendingZero = noResets
pendingZero.pendingRedemption = true
assert(pendingZero.badgeTitle(at: resetTestNow) == "–")
assert(pendingZero.balanceLabel(at: resetTestNow) == "上次操作待核对")
var pendingCachedZero = cachedZero
pendingCachedZero.pendingRedemption = true
assert(pendingCachedZero.badgeTitle(at: resetTestNow) == "–")
assert(pendingCachedZero.balanceLabel(at: resetTestNow) == "上次操作待核对")
let partial = BankedResetSnapshot(accountID: "outlook", availableCount: 2, lastFetchedAt: resetTestNow,
                                  fetchStatus: "success", cards: [firstReset])
assert(partial.currentCount(at: resetTestNow + 601) == nil)
for state in ["unknown", "authRequired"] {
    let unavailable = BankedResetSnapshot(accountID: "gmail", availableCount: 0, lastFetchedAt: resetTestNow,
                                           fetchStatus: state, cards: [])
    assert(unavailable.currentCount(at: resetTestNow) == nil)
    assert(unavailable.badgeTitle(at: resetTestNow) == "–")
}
for (balance, lastRead) in [(nil, nil), (0, nil), (1, resetTestNow)] as [(Int?, Double?)] {
    let failed = BankedResetSnapshot(accountID: "gmail", availableCount: balance, lastFetchedAt: lastRead,
                                     fetchStatus: "failed", cards: [])
    assert(failed.balanceLabel(at: resetTestNow) == "读取失败" && failed.badgeTitle(at: resetTestNow) == "–")
}

// Account identity and reset-card data survive a route change and an app restart.
var routed = menu.snapshot
routed.cards[0].displayName = "土"
routed.cards[0].bankedReset = twoResets
routed.cards[0].quota = QuotaSnapshot(windows: [
    QuotaWindow(minutes: 300, remainingPercent: 62, resetsAt: resetTestNow + 13_680),
    QuotaWindow(minutes: 10_080, remainingPercent: 18, resetsAt: resetTestNow + 2 * secondsPerDay),
], updatedAt: resetTestNow, error: "", stale: false)
routed.cards[1].displayName = "美"
routed.cards[1].bankedReset = cachedZero
routed.cards[1].quota = QuotaSnapshot(windows: [
    QuotaWindow(minutes: 300, remainingPercent: 72, resetsAt: resetTestNow + 10_560),
    QuotaWindow(minutes: 10_080, remainingPercent: 12, resetsAt: resetTestNow + 2 * secondsPerDay),
], updatedAt: resetTestNow, error: "", stale: false)
routed.currentName = "b"
menu.snapshot = routed
assert(menu.panelModel.data.subscription?.name == "b")
assert(menu.panelModel.data.activeCodexName == "b")
assert(menu.panelModel.data.codexCards.map(\.name) == ["a", "b"])
let desktopCodex = DesktopCardSnapshot(popover: menu.panelModel.data)
assert(desktopCodex.codexAccounts.map(\.id) == ["a", "b"])
assert(desktopCodex.codexAccounts.map(\.isCurrent) == [false, true])
assert(desktopCodex.overviewCodexAccount?.weeklyPercent == 12)
let codexMinimum = menu.panelModel.data.lowestQuota(for: .codex, now: Date())
assert(codexMinimum.percent == 12 && codexMinimum.warning == .low)
assertLimitArcStatusItem(menu)
assertStatusIconPixels(menu.item.button!.image!, appearance: .aqua, dot: (255, 149, 0), dark: false)
routed.currentName = emerald.name
routed.currentEmail = nil
routed.currentIsAPI = true
menu.snapshot = routed
let codexChoices = menu.panelModel.data.quickSwitchChoices(for: .codex)
assert(codexChoices.map(\.title) == ["土", "美", emerald.title])
assert(codexChoices.map(\.current) == [false, false, true])
assert(menu.panelModel.data.activeCodexName == nil && menu.panelModel.data.codexCards.map(\.name) == ["a", "b"])
let desktopEmerald = DesktopCardSnapshot(popover: menu.panelModel.data)
assert(desktopEmerald.isAPIRouteActive && desktopEmerald.overviewCodexAccount?.id == "b")
assert(desktopEmerald.codexAccounts.map(\.isCurrent) == [false, false])
assert(!desktopEmerald.orbCandidates.contains { $0.pool == .codex })
assert(menu.panelModel.data.subscription?.bankedReset?.hasCachedZeroAfterFailure == true)
assert(PopoverQuotaPair(codex: menu.panelModel.data.subscription?.quota, now: Date()).fiveHour.percent == 72)
assert(menu.panelModel.data.lowestQuota(for: .codex, now: Date()).percent == 12)
let relaunched = MenuApp(preferences: testPreferences)
relaunched.snapshot = routed
assert(relaunched.panelModel.data.subscription?.name == "b")
assert(PopoverSubscription.displayed(in: routed, last: nil)?.name == "a")
var removed = routed
removed.cards.removeLast()
assert(PopoverSubscription.displayed(in: removed, last: PopoverSubscription(routed.cards[1]))?.name == "a")

// A secondary account's reset details stay open during refresh and close if its identity changes.
let secondaryResetPage = PopoverPage.resetCards(PopoverSubscription(routed.cards[0]))
menu.panelModel.open(secondaryResetPage)
menu.render()
assert(menu.panelModel.selection.page == secondaryResetPage)
menu.snapshot.cards[0] = AccountCard(email: "different@outlook.com", name: "a", state: "enabled", bankedReset: twoResets)
assert(menu.panelModel.selection.page == .main)
menu.snapshot = routed

let codexAccountStep: CGFloat = 101
let overviewAccountStep: CGFloat = 40
let overviewEmeraldCenter: CGFloat = 132
let emeraldRowHeight: CGFloat = 32
do {
    let model = PopoverViewModel()
    model.data = menu.panelModel.data
    let overviewGeminiID = AntigravityQuotaGroup.ID(name: "Gemini Models", occurrence: 0)
    let overviewClaudeID = AntigravityQuotaGroup.ID(name: "Claude and GPT models", occurrence: 0)
    let overviewSnapshot = AntigravityQuotaSnapshot(
        accountID: AntigravityQuotaSnapshot.currentAccountID,
        groups: [
            AntigravityQuotaGroup(id: overviewGeminiID, name: overviewGeminiID.name, description: nil, buckets: [
                .init(id: .init(group: overviewGeminiID, bucketID: "gemini-5h", occurrence: 0), name: nil, window: "5h", remainingFraction: 0.85, resetTime: nil),
                .init(id: .init(group: overviewGeminiID, bucketID: "gemini-weekly", occurrence: 0), name: nil, window: "weekly", remainingFraction: 0.72, resetTime: nil),
            ]),
            AntigravityQuotaGroup(id: overviewClaudeID, name: overviewClaudeID.name, description: nil, buckets: [
                .init(id: .init(group: overviewClaudeID, bucketID: "3p-5h", occurrence: 0), name: nil, window: "5h", remainingFraction: 0.90, resetTime: nil),
                .init(id: .init(group: overviewClaudeID, bucketID: "3p-weekly", occurrence: 0), name: nil, window: "weekly", remainingFraction: 0.65, resetTime: nil),
            ]),
        ],
        fetchedAt: Date()
    )
    model.data.antigravityState = .init(status: .success, snapshot: overviewSnapshot, isStale: false, lastError: nil, retryAt: nil)
    let desktopAccounts = DesktopCardSnapshot(popover: model.data).antigravityAccounts
    assert(desktopAccounts.map(\.id) == [AntigravityQuotaSnapshot.currentAccountID])
    assert(desktopAccounts.map(\.isCurrent) == [true])
    let displayedPools = DesktopCardLayout.mediumPages(for: DesktopCardSnapshot(popover: model.data), windowWidth: 480)[0].antigravityPools
    assert(displayedPools.map(\.id) == ["gemini", "claude"])
    assert(model.data.quickSwitchChoices(for: .antigravity).isEmpty)
    model.data.emerald.health = .init(phase: .verified, observation: nil, checkedAt: Date(), canCheck: true)
    model.data.emerald.week = EmeraldBin(successCount: 94, count: 6)
    model.data.snapshot.today?.periods?[1] = PeriodStatus(time: "11:30", state: "failed", text: "执行失败")
    model.resetDetails = menu.panelModel.resetDetails
    var frame = NSRect(x: 0, y: 0, width: 1_280, height: 900)
    let fixture = PopoverFixture(host: PopoverHost(model: model, visibleFrame: { frame }))
    defer { fixture.close() }
    let panel = fixture.view
    assert((panel as? NSVisualEffectView)?.material == .popover)
    waitForPopover {
        panel.bounds.width == 368 && (395...445).contains(panel.bounds.height) && fixture.scrollView != nil
    }
    assert(fixture.contentTop < 82, "The Overview scroll area starts directly below the tiles")
    let overviewHeight = panel.bounds.height
    let hostingView = panel.subviews.first
    var refreshes = 0, quits = 0, statistics = 0, settingsOpens = 0, usageStatsOpens = 0, cardToggles = 0, aboutOpens = 0
    var records: [PanelService] = []
    var switches: [String] = []
    model.onAction = { action in
        switch action {
        case .refresh: refreshes += 1
        case .quit: quits += 1
        case .statistics: statistics += 1
        case .manageAccounts, .openSettings: settingsOpens += 1
        case .usageStats: usageStatsOpens += 1
        case .toggleDesktopCardHidden: cardToggles += 1
        case .about: aboutOpens += 1
        case .wakeRecords(let service): records.append(service)
        case .selectConnection(let name): switches.append(name)
        default: break
        }
    }
    try savePopoverPreview(panel, as: "Overview-Light")
    try savePopoverPreview(panel, as: "Overview-Dark", appearance: .darkAqua)
    let firstOverviewCodex = fixture.contentTop + 54
    let secondOverviewCodex = firstOverviewCodex + overviewAccountStep
    assert(!fixture.hasActiveBackground(on: .overview, fromTop: firstOverviewCodex))
    assert(!fixture.hasActiveBackground(on: .overview, fromTop: secondOverviewCodex))
    assert(fixture.quickSwitch == nil, "Overview has no owning-service switcher")
    let overviewAgyRow = fixture.contentTop + fixture.scrollView!.documentView!.bounds.height - 18
    assert(fixture.hasActiveBackground(on: .overview, fromTop: fixture.contentTop + overviewEmeraldCenter), "Only Emerald is active for Codex")

    fixture.click(x: 139, fromTop: fixture.contentTop + overviewEmeraldCenter)
    assert(statistics == 0 && switches.isEmpty && model.selection.tile == .overview,
           "Clicking the current Emerald card on Overview keeps the panel open")
    fixture.click(x: panel.bounds.width - 28, fromTop: fixture.contentTop + overviewEmeraldCenter)
    assert(statistics == 1 && switches.isEmpty && model.selection.tile == .overview,
           "The trailing chevron on Overview's Emerald card opens statistics")
    fixture.click(x: 139, fromTop: panel.bounds.height - 70)
    assert(model.selection.page == .wakeSettings && fixture.host.popover.isShown, "Overview wake summary opens settings")
    fixture.sendKey("\u{1b}", code: 53, modifiers: [])
    waitForPopover { panel.bounds.height == overviewHeight && fixture.moreButtonFrame != nil }
    try fixture.checkEmailHover(routed.cards[0].email, x: 330, fromTop: firstOverviewCodex)
    fixture.click(x: 139, fromTop: overviewAgyRow)
    assert(model.selection.tile == .antigravity)
    fixture.sendKey("1")
    waitForPopover { panel.bounds.height == overviewHeight }
    fixture.click(x: 139, fromTop: firstOverviewCodex)
    assert(switches == ["a"] && model.selection.tile == .overview)
    switches.removeAll()
    fixture.click(x: 139, fromTop: fixture.contentTop + 20)
    assert(model.selection.tile == .codex)
    waitForPopover {
        guard let scroll = fixture.scrollView, let height = scroll.documentView?.bounds.height else { return false }
        return fixture.quickSwitch != nil && height > 230 && scroll.documentVisibleRect.height >= height - 1
    }
    let quick = fixture.quickSwitch!
    let quickFrame = panel.convert(quick.bounds, from: quick)
    assert(quickFrame.minX > 50 && abs(quickFrame.maxX - (panel.bounds.width - 18)) < 1)
    let switchFromBottom = fixture.contentTop - (panel.bounds.maxY - quickFrame.midY)
    assert((20...34).contains(switchFromBottom), "The switch strip is centered in the service header")
    try fixture.checkEmailHover(routed.cards[0].email, x: 330, fromTop: fixture.contentTop + 68, preview: "Codex-Email-Hover-Light")
    try fixture.checkEmailHover(routed.cards[1].email, fromTop: panel.bounds.maxY - quickFrame.midY)
    let codexListHeight = fixture.scrollView!.documentView!.bounds.height
    let accountListHeight = codexAccountStep * CGFloat(routed.cards.count) - 13
    assert(abs(codexListHeight - accountListHeight - PopoverLayout.sectionSpacing - emeraldRowHeight) <= 1,
           "The Emerald status uses a single row beneath the accounts")
    let emeraldSummary = fixture.contentTop + codexListHeight - emeraldRowHeight / 2
    assert(fixture.hasActiveBackground(on: .codex, fromTop: emeraldSummary))
    fixture.click(x: 139, fromTop: emeraldSummary)
    assert(statistics == 1 && switches.isEmpty && model.selection.page == .main,
           "Clicking the current API keeps the Codex list open")
    fixture.click(x: panel.bounds.width - 28, fromTop: emeraldSummary)
    assert(statistics == 2 && switches.isEmpty && model.selection.page == .main,
           "The trailing chevron on Codex's Emerald card opens statistics")
    try savePopoverPreview(panel, as: "Codex-API-Route-Light")
    try savePopoverPreview(panel, as: "Codex-API-Route-Dark", appearance: .darkAqua)
    let codexHeight = panel.bounds.height
    assert(panel.subviews.first === hostingView)
    for (index, account) in routed.cards.enumerated() {
        let heading = fixture.contentTop + 18 + CGFloat(index) * codexAccountStep
        assert(!fixture.hasActiveBackground(on: .codex, fromTop: heading))
        fixture.click(x: panel.bounds.width - 25, fromTop: heading)
        assert(model.selection.page == .resetCards(PopoverSubscription(account)))
        assert(switches.isEmpty, "The reset button has its own hit target")
        waitForPopover { panel.bounds.width == 368 && panel.bounds.height < codexHeight }
        if index == 0 { try savePopoverPreview(panel, as: "Reset-Cards-Light") }
        fixture.sendKey("\u{1b}", code: 53, modifiers: [])
        waitForPopover { fixture.quickSwitch != nil && abs(panel.bounds.height - codexHeight) <= 1 }
    }
    fixture.click(x: 140, fromTop: fixture.contentTop + 44)
    assert(switches == ["a"] && model.selection.page == .main, "Clicking a quota bar switches the account")

    let codexIDs = model.data.codexCards.map(\.name)
    let choiceIDs = model.data.quickSwitchChoices(for: .codex).map(\.id)
    let accountTop = fixture.contentTop
    model.data.snapshot.currentName = "a"
    model.data.snapshot.currentIsAPI = false
    waitForPopover { fixture.hasActiveBackground(on: .codex, fromTop: accountTop + 18) }
    assert(!fixture.hasActiveBackground(on: .codex, fromTop: accountTop + codexAccountStep + 18))

    var reordered = model.data
    reordered.snapshot.cards.reverse()
    reordered.snapshot.currentName = "b"
    model.data = reordered
    waitForPopover { fixture.hasActiveBackground(on: .codex, fromTop: accountTop + codexAccountStep + 18) }
    assert(abs(fixture.contentTop - accountTop) < 1 && !fixture.hasActiveBackground(on: .codex, fromTop: accountTop + 18))
    assert(!fixture.hasActiveBackground(on: .codex, fromTop: emeraldSummary))
    assert(model.data.codexCards.map(\.name) == codexIDs && codexIDs == ["a", "b"])
    assert(model.data.quickSwitchChoices(for: .codex).map(\.id) == choiceIDs)
    assert(model.data.quickSwitchChoices(for: .codex).map(\.current) == [false, true, false])
    try savePopoverPreview(panel, as: "Codex-Light")
    try savePopoverPreview(panel, as: "Codex-Dark", appearance: .darkAqua)
    fixture.click(x: 140, fromTop: fixture.contentTop + codexAccountStep + 44)
    assert(switches == ["a"], "The active account does not switch again")
    fixture.click(x: panel.bounds.width - 25, fromTop: fixture.contentTop + codexAccountStep + 18)
    assert(model.selection.page == .resetCards(PopoverSubscription(routed.cards[1])), "The current account stays in its saved position")
    fixture.sendKey("\u{1b}", code: 53, modifiers: [])
    waitForPopover { fixture.quickSwitch != nil && abs(panel.bounds.height - codexHeight) <= 1 }
    model.data.canSwitchCodex = false
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    fixture.click(x: 139, fromTop: emeraldSummary)
    assert(switches == ["a"] && statistics == 2, "API cards respect the Codex switch lock")
    model.data.canSwitchCodex = true
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    fixture.click(x: panel.bounds.width - 27, fromTop: emeraldSummary)
    assert(switches == ["a"] && statistics == 3 && model.selection.page == .main,
           "The trailing chevron has its own statistics hit target even when Emerald is inactive")
    fixture.click(x: panel.bounds.width - 60, fromTop: emeraldSummary)
    assert(switches == ["a", emerald.name] && statistics == 3 && model.selection.page == .main,
           "The Emerald health label is part of the route switch target")
    fixture.clickQuickSwitch(fromTrailing: 22)
    assert(switches == ["a", emerald.name, emerald.name], "The rightmost quick switch selects the Emerald route")

    fixture.sendKey("1")
    waitForPopover { fixture.quickSwitch == nil && abs(panel.bounds.height - overviewHeight) <= 1 }
    assert(!fixture.hasActiveBackground(on: .overview, fromTop: firstOverviewCodex))
    assert(fixture.hasActiveBackground(on: .overview, fromTop: secondOverviewCodex), "Overview marks the same saved Codex row")
    assert(!fixture.hasActiveBackground(on: .overview, fromTop: fixture.contentTop + overviewEmeraldCenter))
    fixture.click(x: 139, fromTop: fixture.contentTop + overviewEmeraldCenter)
    assert(switches == ["a", emerald.name, emerald.name, emerald.name] && statistics == 3,
           "Clicking the Emerald card on Overview switches to the API route")

    for tile in PopoverTile.allCases {
        fixture.sendKey(String(tile.rawValue))
        assert(model.selection.tile == tile)
    }
    fixture.sendKey("4")
    assert(model.selection.tile == .antigravity, "⌘4 is unassigned")
    fixture.sendKey("2", modifiers: [.option, .command])
    assert(model.selection.tile == .antigravity)
    fixture.sendKey("2")
    fixture.sendKey("r", window: fixture.window)
    assert(refreshes == 0)
    fixture.sendKey("r")
    fixture.sendKey("q")
    assert(refreshes == 1 && quits == 1)
    waitForPopover { fixture.quickSwitch != nil && abs(panel.bounds.height - codexHeight) <= 1 }

    let moreFrame = fixture.moreButtonFrame!
    assert(moreFrame.height == 24 && (10...12).contains(moreFrame.minY))
    assert(abs(moreFrame.maxX - (panel.bounds.maxX - 18)) < 1)
    let footerHeight = panel.bounds.height - fixture.contentTop - fixture.scrollView!.bounds.height
    assert((94...99).contains(footerHeight), "The wake summary and single action row retain their vertical padding")
    let refreshX = moreFrame.minX - 4 - 13
    fixture.click(x: refreshX, fromTop: panel.bounds.height - moreFrame.midY)
    assert(refreshes == 2, "Refresh icon sits immediately to the left of the settings icon")
    let previousHealth = model.data.emerald.health
    model.data.emerald.health = .init(phase: .detecting, observation: nil, checkedAt: Date(), canCheck: false)
    model.data.canRefreshCodex = false
    model.data.refreshingCodex = true
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
    fixture.click(x: refreshX, fromTop: panel.bounds.height - moreFrame.midY)
    fixture.sendKey("r")
    assert(refreshes == 2, "Refresh waits for the current request")
    model.data.canRefreshCodex = true
    model.data.refreshingCodex = false
    model.data.emerald.health = previousHealth

    fixture.chooseMoreItem("设置…") { nativeMenu in
        assert(nativeMenu.items.map { $0.isSeparatorItem ? "—" : $0.title } ==
               ["设置…", "—", "断连统计与仪表盘", "Codex 本地用量统计…", "唤醒记录", "隐藏桌面卡片", "—", "关于 LimitArc", "退出 LimitArc"])
        assert(nativeMenu.items.first?.keyEquivalent == "," && nativeMenu.items.first?.keyEquivalentModifierMask == .command)
        assert(nativeMenu.items.last?.keyEquivalent == "q" && nativeMenu.items.last?.keyEquivalentModifierMask == .command)
        assert(fixture.host.popover.isShown && fixture.host.popover.behavior == .applicationDefined)
        fixture.host.close() // The application's focus-loss callback uses this path.
        fixture.host.popover.performClose(nil)
        assert(fixture.host.popover.isShown, "The tracking menu protects the popover from focus loss")
    }
    waitForPopover { settingsOpens == 1 && fixture.host.popover.behavior == .transient }
    assert(switches == ["a", emerald.name, emerald.name, emerald.name])

    fixture.click(x: 139, fromTop: panel.bounds.height - 70)
    assert(model.selection.page == .wakeSettings && fixture.host.popover.isShown, "Codex wake summary opens settings")
    waitForPopover { fixture.scrollView != nil && (49...52).contains(fixture.contentTop) }
    assert(panel.bounds.width == 368)
    fixture.click(x: 44, fromTop: 26)
    assert(model.selection.page == .main && fixture.host.popover.isShown)
    waitForPopover { fixture.quickSwitch != nil && abs(panel.bounds.height - codexHeight) <= 1 }

    fixture.chooseMoreItem("Codex 本地用量统计…")
    waitForPopover { usageStatsOpens == 1 }
    fixture.chooseMoreItem("隐藏桌面卡片")
    waitForPopover { cardToggles == 1 }
    fixture.chooseMoreItem("关于 LimitArc")
    waitForPopover { aboutOpens == 1 }
    fixture.chooseMoreItem("唤醒记录")
    waitForPopover { records == [.codex] }
    fixture.chooseMoreItem("断连统计与仪表盘")
    waitForPopover { statistics == 4 }
    fixture.chooseMoreItem("退出 LimitArc")
    waitForPopover { quits == 2 }

    let originalData = model.data
    let extraRoutes = (1...7).map { index in
        APIConnection(name: "backup-\(index)", host: "backup\(index).example.invalid", displayName: "Backup route \(index)")
    }
    model.data.snapshot.apiConnections = [emerald] + extraRoutes
    model.data.snapshot.currentName = extraRoutes.last!.name
    model.data.snapshot.currentIsAPI = true
    model.data.apiHealth[extraRoutes.last!.name] = .init(phase: .failed, observation: nil, checkedAt: nil, canCheck: true)
    fixture.sendKey("1")
    waitForPopover { fixture.quickSwitch == nil }
    fixture.sendKey("2")
    waitForPopover {
        guard let scroll = fixture.quickSwitch, let width = scroll.documentView?.bounds.width else { return false }
        return width > scroll.bounds.width
    }
    let strip = fixture.quickSwitch!
    assert(strip.hasHorizontalScroller == false)
    assert(strip.documentVisibleRect.minX == 0, "A selected route does not move the strip on presentation")
    let end = strip.documentView!.bounds.width - strip.documentVisibleRect.width
    strip.contentView.scroll(to: NSPoint(x: end, y: strip.documentVisibleRect.minY))
    strip.reflectScrolledClipView(strip.contentView)
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    let rightEdge = strip.documentVisibleRect.minX
    assert(abs(rightEdge - end) < 1)
    assert(model.data.quickSwitchChoices(for: .codex).last?.current == true)
    assert(model.data.quickSwitchChoices(for: .codex).last?.health == .failed)
    fixture.clickQuickSwitch(fromTrailing: 22)
    assert(switches.last == extraRoutes.last!.name, "The last API is clickable after scrolling the strip")
    let previousRoute = extraRoutes[extraRoutes.count - 2]
    let routeIDs = model.data.quickSwitchChoices(for: .codex).map(\.id)
    var reorderedRoutes = model.data
    reorderedRoutes.snapshot.apiConnections!.reverse()
    reorderedRoutes.snapshot.currentName = previousRoute.name
    model.data = reorderedRoutes
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    assert(abs(strip.documentVisibleRect.minX - rightEdge) < 1, "Route selection keeps the switcher in place")
    assert(model.data.quickSwitchChoices(for: .codex).map(\.id) == routeIDs)
    waitForPopover { panel.bounds.height == PopoverHost.maximumHeight && fixture.scrollView!.documentView!.bounds.height > 400 }
    let routesScroll = fixture.scrollView!
    routesScroll.contentView.scroll(to: NSPoint(x: 0, y: routesScroll.documentView!.bounds.height - routesScroll.documentVisibleRect.height))
    routesScroll.reflectScrolledClipView(routesScroll.contentView)
    // Let SwiftUI update its hit areas after AppKit moves the clip view.
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    waitForPopover { abs(routesScroll.documentView!.bounds.height - routesScroll.documentVisibleRect.maxY) < 2 }
    try savePopoverPreview(panel, as: "Codex-Many-Routes")
    let lastRouteCenter = fixture.contentTop + routesScroll.bounds.height - 23
    let previousSwitches = switches
    fixture.click(x: 139, fromTop: lastRouteCenter)
    assert(switches == previousSwitches + [extraRoutes.last!.name] && model.selection.page == .main,
           "An ordinary API card switches even when its health check failed")
    fixture.click(x: panel.bounds.width - 28, fromTop: lastRouteCenter)
    assert(switches == previousSwitches + [extraRoutes.last!.name], "The details button has its own hit target")
    assert(model.selection.page == .apiHealth(extraRoutes.last!.name), "Other Codex APIs retain their connection view")
    waitForPopover { panel.bounds.width == 368 && panel.bounds.height < 200 && fixture.moreButtonFrame == nil }
    try savePopoverPreview(panel, as: "API-Health-Light")
    fixture.sendKey("\u{1b}", code: 53, modifiers: [])
    assert(model.selection.page == .main && fixture.host.popover.isShown)

    model.data = originalData
    model.data.snapshot.cards = (1...24).map {
        AccountCard(email: "example\($0)@example.invalid", name: "account-\($0)", state: "enabled")
    }
    frame.size = NSSize(width: 324, height: 480)
    fixture.host.synchronizeSize()
    waitForPopover { panel.bounds.size == NSSize(width: 308, height: 444) }
    let scroll = fixture.scrollView!
    let initialViewport = scroll.documentVisibleRect
    assert(scroll.documentView!.bounds.height > initialViewport.height)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentView!.bounds.height - initialViewport.height))
    scroll.reflectScrolledClipView(scroll.contentView)
    assert(scroll.documentVisibleRect.minY > initialViewport.minY)
    fixture.chooseMoreItem("设置…")
    waitForPopover { settingsOpens == 2 }
    assert(settingsOpens == 2 && model.selection.page == .main, "Menu actions stay clickable after scrolling the account list")
    fixture.click(x: 46, fromTop: 36)
    assert(model.selection.tile == .overview, "Tiles stay visible above the account viewport")
    frame.size = NSSize(width: 319, height: 305)
    fixture.host.synchronizeSize()
    model.open(.wakeSettings)
    waitForPopover { panel.bounds.size == NSSize(width: 303, height: 269) }
    assert(panel.subviews.first === hostingView)
    fixture.sendKey("\u{1b}", code: 53, modifiers: [])
    assert(model.selection.page == .main && fixture.host.popover.isShown)
    waitForPopover {
        guard let scroll = fixture.scrollView else { return false }
        return (144..<152).contains(scroll.bounds.height) && fixture.moreButtonFrame != nil
    }
    fixture.chooseMoreItem("设置…")
    waitForPopover { settingsOpens == 3 }
    assert(settingsOpens == 3 && model.selection.page == .main, "Even on a short display the bottom actions stay in reach")
    fixture.sendKey("\u{1b}", code: 53, modifiers: [])
    assert(!fixture.host.popover.isShown)
    fixture.sendKey("q", window: fixture.window)
    assert(quits == 2)
}
print("Popover checks passed: 368 pt layout, fixed account order, active backgrounds, direct status links, and native menu tracking.")

// The verified switch still uses the existing bridge and retains its failure state.
do {
    menu.snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))
    menu.snapshot.cards[0].displayName = "土"
    menu.panelModel.select(.codex)
    let fixture = PopoverFixture(host: menu.panelHost)
    defer { fixture.close() }
    let process = Process()
    let input = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/cat")
    process.standardInput = input
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    menu.loginBridge.process = process
    menu.loginBridge.input = input.fileHandleForWriting
    menu.refreshing = true
    menu.refreshingQuota = true
    defer {
        menu.loginBridge.stop()
        process.waitUntilExit()
        menu.refreshing = false
        menu.refreshingQuota = false
    }
    func deliver(_ code: Int32, _ output: String) {
        let bridge = menu.loginBridge
        bridge.pending.removeValue(forKey: bridge.nextID)!(code, output)
    }
    func secondCardIsVisible() -> Bool {
        guard fixture.host.popover.isShown, fixture.quickSwitch != nil, fixture.scrollView != nil else { return false }
        return fixture.emailTarget(menu.snapshot.cards[1].email, x: 130,
                                   fromTop: fixture.contentTop + codexAccountStep + 44) != nil
    }

    waitForPopover { secondCardIsVisible() }
    fixture.clickQuickSwitch(accountEmail: menu.snapshot.cards[0].email)
    assert(menu.loginBridge.pending.isEmpty)
    fixture.clickQuickSwitch(fromTrailing: 22)
    assert(menu.panelModel.data.switchingConnection == emerald.name && !menu.panelModel.data.canSwitchCodex)
    assert(menu.snapshot.currentName == "a")
    let confirm = Timer(timeInterval: 0.05, repeats: false) { _ in
        assert(app.modalWindow != nil)
        app.stopModal(withCode: .alertSecondButtonReturn)
    }
    RunLoop.main.add(confirm, forMode: .modalPanel)
    deliver(0, #"{"requiresConfirmation":true}"#)
    assert(menu.panelModel.data.switchingConnection == emerald.name && menu.loginBridge.pending.count == 1)
    deliver(0, apiSelectionJSON)
    assert(menu.panelModel.data.currentAPI?.name == emerald.name && menu.panelModel.data.subscription?.name == "a")
    assert(menu.panelModel.data.connectionFeedback == "已切换到 Emerald API")
    assert(menu.panelModel.data.connectionHint?.contains("重新打开") == true)

    if !fixture.host.popover.isShown { fixture.show() }
    waitForPopover { secondCardIsVisible() }
    fixture.click(x: 130, fromTop: fixture.contentTop + codexAccountStep + 44)
    assert(menu.panelModel.data.switchingConnection == "b" && menu.loginBridge.pending.count == 1)
    let dismissFailure = Timer(timeInterval: 0.05, repeats: false) { _ in
        assert(app.modalWindow != nil)
        app.stopModal(withCode: .alertFirstButtonReturn)
    }
    RunLoop.main.add(dismissFailure, forMode: .modalPanel)
    deliver(1, "测试切换失败详情")
    assert(menu.panelModel.data.connectionFeedback == "切换失败" && menu.panelModel.data.currentAPI?.name == emerald.name)
    waitForPopover { secondCardIsVisible() }
    fixture.clickQuickSwitch(accountEmail: menu.snapshot.cards[1].email)
    assert(menu.panelModel.data.connectionFeedback == "正在切换…")
    deliver(0, """
    {"currentName":"b","currentEmail":"second@gmail.com","currentMessage":"跟随运行中的 Codex"}
    """)
    assert(menu.panelModel.data.currentAPI == nil && menu.panelModel.data.subscription?.name == "b")
    assert(menu.panelModel.data.connectionFeedback == "已切换到 second")
}
print("Codex switching passed: inline confirmation, verified selection, subscription retention, failure, and retry.")

// Use the real Swift actions against the same CLI argument and JSON boundary.
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("src", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let log = root.appendingPathComponent("wake-argv.jsonl")
    try """
    from pathlib import Path
    import json, sys
    args = sys.argv[1:]
    with (Path(__file__).resolve().parent.parent / 'wake-argv.jsonl').open('a') as log:
        print(json.dumps(args), file=log)
    if args[0] == 'agy-wake-toggle':
        targets = [{'accountID': 'current', 'pool': 'gemini', 'model': 'gemini-3.8-flash-medium'}]
        if '--pool' in args:
            targets.append({'accountID': 'current', 'pool': 'claude_gpt', 'model': 'claude-opus-4-6'})
        print(json.dumps({'enabled': True, 'targets': targets}))
    elif args[0] == 'account-rename':
        print(json.dumps({'name': args[2], 'displayName': args[3].split('=', 1)[1] or None}))
    """.write(to: source.appendingPathComponent("menu_backend.py"), atomically: true, encoding: .utf8)
    let wake = MenuApp(preferences: testPreferences)
    wake.snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))
    wake.root = root.path
    wake.python = "/usr/bin/python3"
    wake.refreshing = true // Exercise local save feedback independently of the subsequent poll.
    wake.panelModel.open(.wakeSettings)
    wake.panelModel.onAction(.toggleCodexWake("a", false))
    assert(wake.panelModel.data.updatingCodexWake == "a" && wake.panelModel.data.snapshot.cards[0].active == true)
    waitForPopover { wake.panelModel.data.updatingCodexWake == nil }
    assert(wake.panelModel.data.snapshot.cards[0].active == false)
    wake.panelModel.onAction(.toggleAntigravityWake(true))
    assert(wake.panelModel.data.updatingAntigravityWake == "current")
    waitForPopover { wake.panelModel.data.updatingAntigravityWake == nil }
    assert(wake.panelModel.data.wakeModel(.gemini) == "gemini-3.8-flash-medium")
    assert(wake.panelModel.data.wakeModel(.claudeGPT) == nil)
    wake.panelModel.onAction(.togglePoolWake(.claudeGPT, true))
    assert(wake.panelModel.data.updatingAntigravityWake == "current:claude_gpt")
    waitForPopover { wake.panelModel.data.updatingAntigravityWake == nil }
    assert(wake.panelModel.data.wakeModel(.claudeGPT) == "claude-opus-4-6")
    assert(wake.panelModel.selection.page == .wakeSettings)

    wake.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    defer { NSStatusBar.system.removeStatusItem(wake.item) }
    wake.refreshingQuota = true
    wake.panelModel.select(.codex)
    let fixture = PopoverFixture(host: wake.panelHost)
    defer { fixture.close() }
    waitForPopover {
        guard let scroll = fixture.scrollView, let height = scroll.documentView?.bounds.height else { return false }
        return fixture.quickSwitch != nil && scroll.documentVisibleRect.height >= height - 1
            && fixture.emailTarget(wake.snapshot.cards[1].email, x: nil,
                                   fromTop: fixture.contentTop + codexAccountStep + 18) != nil
    }
    fixture.editAlias(after: "second", fromTop: fixture.contentTop + codexAccountStep + 18,
                      initialValue: "", newValue: "工作号")
    waitForPopover { fixture.host.popover.isShown && wake.renamingAccount == nil }
    let choices = wake.panelModel.data.quickSwitchChoices(for: .codex)
    assert(choices[1].title == "工作号" && choices[1].help == "second@gmail.com")
    assert(wake.panelModel.data.codexCards.map(\.name) == ["a", "b"] && wake.panelModel.data.activeCodexName == "a")
    let commands = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode([String].self, from: Data($0.utf8))
    }
    assert(commands == [
        ["account-off", "--account", "a"],
        ["agy-wake-toggle", "--account-id", "current", "--enable"],
        ["agy-wake-toggle", "--account-id", "current", "--pool", "claude_gpt", "--enable"],
        ["account-rename", "--account", "b", "--display-name=工作号"],
    ])
}
print("Wake settings checks passed: account toggles, model-pool toggle, and saved-state feedback.")
print("Codex rename checks passed: inline pencil, existing save command, and preserved active account.")

// Exercise wake model selection actions for Codex and Antigravity without disturbing the existing wake-argv sequence above.
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("src", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let log = root.appendingPathComponent("model-argv.jsonl")
    try """
    from pathlib import Path
    import json, sys
    args = sys.argv[1:]
    with (Path(__file__).resolve().parent.parent / 'model-argv.jsonl').open('a') as log:
        print(json.dumps(args), file=log)
    if args[0] == 'codex-wake-model':
        model = next((a.split('=', 1)[1] for a in args if a.startswith('--model=')), '') or None
        effort = next((a.split('=', 1)[1] for a in args if a.startswith('--effort=')), '') or None
        print(json.dumps({
            'codexWakeModel': model,
            'codexWakeReasoningEffort': effort,
            'effectiveCodexWakeModel': model or 'gpt-6-luna',
            'effectiveCodexWakeReasoningEffort': effort or 'low',
            'recommendedCodexWakeModel': 'gpt-6-luna',
            'recommendedCodexWakeReasoningEffort': 'low',
        }))
    elif args[0] == 'agy-wake-models':
        print(json.dumps({
            'enabled': True,
            'targets': [{'accountID': 'current', 'pool': 'gemini', 'model': 'gemini-4-hydrogen-low'}],
            'models': [
                {'slug': 'gemini-4-hydrogen-low', 'label': 'Gemini 4 Hydrogen (Low)', 'pool': 'gemini'},
                {'slug': 'gemini-4-carbon-low', 'label': 'Gemini 4 Carbon (Low)', 'pool': 'gemini'},
            ],
            'recommendedModels': {'gemini': 'gemini-4-hydrogen-low', 'claude_gpt': 'claude-sonnet-5-5-low'},
            'configuredModels': {},
            'modelsUpdatedAt': '2026-12-02T03:00:00Z',
        }))
    elif args[0] == 'agy-wake-model':
        model = next((a.split('=', 1)[1] for a in args if a.startswith('--model=')), '') or None
        effective = model or 'gemini-4-hydrogen-low'
        print(json.dumps({
            'enabled': True,
            'targets': [{'accountID': 'current', 'pool': 'gemini', 'model': effective}],
            'models': [
                {'slug': 'gemini-4-hydrogen-low', 'label': 'Gemini 4 Hydrogen (Low)', 'pool': 'gemini'},
                {'slug': 'gemini-4-carbon-low', 'label': 'Gemini 4 Carbon (Low)', 'pool': 'gemini'},
            ],
            'recommendedModels': {'gemini': 'gemini-4-hydrogen-low', 'claude_gpt': 'claude-sonnet-5-5-low'},
            'configuredModels': {'gemini': model} if model else {},
            'modelsUpdatedAt': '2026-12-02T03:00:00Z',
        }))
    """.write(to: source.appendingPathComponent("menu_backend.py"), atomically: true, encoding: .utf8)

    let wakeModels = MenuApp(preferences: testPreferences)
    wakeModels.snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))
    wakeModels.snapshot.effectiveCodexWakeModel = "gpt-6-luna"
    wakeModels.snapshot.effectiveCodexWakeReasoningEffort = "low"
    wakeModels.root = root.path
    wakeModels.python = "/usr/bin/python3"
    wakeModels.refreshing = true
    wakeModels.publishPopover()
    wakeModels.panelModel.open(.wakeSettings)
    assert(wakeModels.panelModel.data.codexWakeModelLabel == "自动最轻 (gpt-6-luna)")
    assert(wakeModels.panelModel.data.codexWakeEffortLabel == "最低 (low)")

    wakeModels.panelModel.onAction(.setCodexWakeModel("gpt-6.2-sol", "high"))
    waitForPopover { !wakeModels.panelModel.data.updatingCodexWakeModel }
    assert(wakeModels.panelModel.data.codexWakeModelLabel == "gpt-6.2-sol")
    assert(wakeModels.panelModel.data.codexWakeEffortLabel == "high")

    wakeModels.panelModel.onAction(.setCodexWakeModel(nil, nil))
    waitForPopover { !wakeModels.panelModel.data.updatingCodexWakeModel }
    assert(wakeModels.panelModel.data.codexWakeModelLabel == "自动最轻 (gpt-6-luna)")

    wakeModels.panelModel.onAction(.refreshAntigravityWakeModels)
    waitForPopover { !wakeModels.panelModel.data.refreshingAntigravityWakeModels }
    assert(wakeModels.panelModel.data.antigravityWakeModelLabel(for: .gemini) == "自动最轻 (gemini-4-hydrogen-low)")

    wakeModels.panelModel.onAction(.setAntigravityWakeModel(.gemini, "gemini-4-carbon-low"))
    waitForPopover { wakeModels.panelModel.data.updatingAntigravityWake == nil }
    assert(wakeModels.panelModel.data.antigravityWakeModelLabel(for: .gemini) == "gemini-4-carbon-low")

    wakeModels.panelModel.onAction(.setAntigravityWakeModel(.gemini, nil))
    waitForPopover { wakeModels.panelModel.data.updatingAntigravityWake == nil }
    assert(wakeModels.panelModel.data.antigravityWakeModelLabel(for: .gemini) == "自动最轻 (gemini-4-hydrogen-low)")

    let modelCommands = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode([String].self, from: Data($0.utf8))
    }
    assert(modelCommands == [
        ["codex-wake-model", "--model=gpt-6.2-sol", "--effort=high"],
        ["codex-wake-model", "--model=", "--effort="],
        ["agy-wake-models"],
        ["agy-wake-model", "--account-id", "current", "--pool", "gemini", "--model=gemini-4-carbon-low"],
        ["agy-wake-model", "--account-id", "current", "--pool", "gemini", "--model="],
    ])
}
print("Wake model selection checks passed: lightweight defaults, overrides, and CLI round-trips.")

// Starting a probe while Outlook is selected and changing the selection while
// it is in flight uses the same independent monitor and the same request.
var emeraldClock = ISO8601DateFormatter().date(from: "2026-11-25T01:00:00Z")!
let emeraldProbe = EmeraldHealthMonitor(now: { emeraldClock })
emeraldProbe.setEnabled(true)
var emeraldReplies: [(EmeraldHealthMonitor.Result) -> Void] = []
emeraldProbe.start { name, reply in
    assert(name == emerald.name)
    emeraldReplies.append(reply)
}
let emeraldMenu = MenuApp(antigravityProvider: GoogleAntigravityQuotaProvider(reader: { .init(groups: []) }),
                          preferences: testPreferences, emeraldHealthMonitor: emeraldProbe)
emeraldMenu.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
emeraldMenu.snapshot = try! JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))
emeraldMenu.snapshot.currentName = "a"
emeraldMenu.render()
assert(emeraldReplies.count == 1 && emeraldProbe.snapshot().phase == .detecting)
emeraldMenu.snapshot.currentName = "b"
emeraldMenu.render()
assert(emeraldReplies.count == 1 && emeraldProbe.snapshot().phase == .detecting)
emeraldReplies[0](.init(outcome: .completed, httpStatus: 200))
assert(emeraldProbe.snapshot().phase == .verified && emeraldMenu.snapshot.currentName == "b")
emeraldClock += 300
emeraldProbe.poll()
assert(emeraldReplies.count == 2)
emeraldReplies[1](.init(outcome: .connection, httpStatus: nil))
assert(emeraldProbe.snapshot().phase == .detecting && emeraldProbe.snapshot().isConfirming && emeraldMenu.snapshot.currentName == "b")
emeraldMenu.snapshot.currentName = "a"
assert(emeraldProbe.snapshot().phase == .detecting && emeraldProbe.snapshot().isConfirming)
emeraldClock += 300
emeraldProbe.poll()
emeraldReplies[2](.init(outcome: .completed, httpStatus: 200))
assert(emeraldProbe.snapshot().phase == .verified && emeraldMenu.snapshot.currentName == "a")
emeraldMenu.snapshot.currentName = "api-1"
emeraldMenu.snapshot.currentIsAPI = true
assertLimitArcStatusItem(emeraldMenu)
emeraldMenu.snapshot.currentName = "api-2"
assertLimitArcStatusItem(emeraldMenu)
emeraldMenu.snapshot.currentName = emerald.name
emeraldClock += 300
emeraldProbe.poll()
assert(emeraldMenu.panelModel.data.emerald.health?.phase == .detecting)
assertLimitArcStatusItem(emeraldMenu)
emeraldReplies[3](.init(outcome: .connection, httpStatus: nil))
assertLimitArcStatusItem(emeraldMenu)

assert(emeraldMenu.panelModel.data.emerald.health?.phase == .detecting)
assert(emeraldMenu.panelModel.data.emerald.health?.isConfirming == true)
assert(emeraldMenu.panelModel.data.emerald.health?.checkedAt == emeraldClock)
assert(emeraldMenu.panelModel.data.emerald.health?.outageStartedAt == nil)
assert(emeraldMenu.panelModel.data.emerald.inlineStatus(now: emeraldClock) == "复检中…")
assert(emeraldMenu.statisticsWindow == nil)
do {
    let fixture = PopoverFixture(host: emeraldMenu.panelHost)
    defer { fixture.close() }
    fixture.sendKey("1")
    waitForPopover {
        guard let scroll = fixture.scrollView, let height = scroll.documentView?.bounds.height else { return false }
        return fixture.quickSwitch == nil && height > 120 && scroll.documentVisibleRect.height >= height - 1
    }
    fixture.click(x: 139, fromTop: fixture.contentTop + overviewEmeraldCenter)
    assert(fixture.host.popover.isShown && emeraldMenu.statisticsWindow == nil,
           "Clicking the current Overview Emerald card keeps the popover open")
    fixture.click(x: fixture.view.bounds.width - 28, fromTop: fixture.contentTop + overviewEmeraldCenter)
    assert(!fixture.host.popover.isShown && emeraldMenu.statisticsWindow?.isVisible == true,
           "The Overview Emerald chevron opens the native statistics window")
}
let statsWindow = emeraldMenu.statisticsWindow!
assert(statsWindow.isVisible && statsWindow.contentMinSize.width >= 660)
let statsHost = statsWindow.contentView as! NSHostingView<EmeraldStatisticsView>
// One incident at the same hour on consecutive reporting dates. Today's row and
// the weekday drill-down must each equal that day's total, including empty days.
func checkDailyStatisticsNavigation() {
    let parse = ISO8601DateFormatter()
    let monday = parse.date(from: "2026-11-23T01:10:00Z")! // 09:10 UTC+8
    let tuesday = monday.addingTimeInterval(86400)
    var clock = tuesday.addingTimeInterval(60)
    let history = EmeraldHistory()
    let monitor = EmeraldHealthMonitor(history: history, now: { clock })
    let route = "daily-navigation"
    monitor.updateTarget(.init(name: route, revision: nil))
    for date in [monday,tuesday] {
        history.sample(route, at: date, result: .init(outcome: .connection, httpStatus: nil), source: "confirmation",
                       monitored: true, onset: .init(first: date, known: true, category: "connection"))
        history.sample(route, at: date.addingTimeInterval(30), result: .init(outcome: .completed, httpStatus: 200),
                       source: "automatic", monitored: true, onset: nil)
        history.interrupt(route, at: date.addingTimeInterval(30), reason: "stop")
    }
    let suite = "LimitArcDailyStats." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let model = EmeraldStatisticsModel(monitor: monitor, preferences: prefs) {}
    model.refresh()
    assert(model.dailyHeading == "今天 · 11月24日 周二" && model.chartBins!.count == 24 && model.chartBins![9].count == 1)
    model.weeklyView = .weekdays
    let totals = model.chartBins!.map(\.count)
    assert(totals == [1,1,0,0,0,0,0])
    for weekday in totals.indices {
        model.weeklyView = .day(weekday)
        let bins = model.chartBins!
        assert(bins.count == 24 && bins.map(\.count).reduce(0,+) == totals[weekday])
    }
    model.weeklyView = .day(0)
    clock = tuesday.addingTimeInterval(86400)
    model.refresh()
    assert(model.dailyHeading == "11月23日 周一")
    model.weeklyView = .today
    assert(model.dailyHeading == "今天 · 11月25日 周三" && model.chartBins!.allSatisfy { $0.count == 0 })
    model.weeklyView = .day(0)
    clock = monday.addingTimeInterval(7 * 86400)
    model.refresh()
    assert(model.weeklyView == .today && model.dailyHeading == "今天 · 11月30日 周一")
}
checkDailyStatisticsNavigation()
let statsModel = statsHost.rootView.model
statsModel.longTerm = true
assert(statsModel.report?.cells.count == 168)
statsWindow.close()
assert(!statsWindow.isVisible && emeraldProbe.isStarted && emeraldProbe.enabled)
emeraldClock += 8
emeraldProbe.poll()
assert(emeraldReplies.count == 5)
emeraldReplies[4](.init(outcome: .timeout, httpStatus: nil))

let week = emeraldMenu.panelModel.data.emerald
assert(week.disconnections == "1 次" && week.availability == "66.7%")
assert(week.health?.checkedAt == emeraldClock && week.health?.phase == .failed)
assert(week.health?.outageStartedAt == emeraldClock.addingTimeInterval(-8))
assert(week.inlineStatus(now: emeraldClock) == "已断连 · 持续 <1m")
assert(week.inlineStatus(now: emeraldClock.addingTimeInterval(120)) == "已断连 · 持续 2m")
do {
    let fixture = PopoverFixture(host: emeraldMenu.panelHost)
    defer { fixture.close() }
    fixture.sendKey("2")
    waitForPopover {
        guard let scroll = fixture.scrollView, let height = scroll.documentView?.bounds.height else { return false }
        return fixture.quickSwitch != nil && scroll.documentVisibleRect.height >= height - 1
            && fixture.emailTarget(emeraldMenu.snapshot.cards[1].email, x: nil,
                                   fromTop: fixture.contentTop + codexAccountStep + 18) != nil
    }
    let codexEmeraldCenter = fixture.contentTop + fixture.scrollView!.documentView!.bounds.height - emeraldRowHeight / 2
    fixture.click(x: 139, fromTop: codexEmeraldCenter)
    assert(fixture.host.popover.isShown && !statsWindow.isVisible, "The current API card keeps the popover open")
    fixture.click(x: fixture.view.bounds.width - 28, fromTop: codexEmeraldCenter)
    waitForPopover { !fixture.host.popover.isShown && emeraldMenu.statisticsWindow === statsWindow && statsWindow.isVisible }
    statsWindow.close()
    assert(!statsWindow.isVisible)
    fixture.show()
    waitForPopover { fixture.moreButtonFrame != nil }
    fixture.chooseMoreItem("断连统计与仪表盘")
    waitForPopover { emeraldMenu.statisticsWindow === statsWindow && statsWindow.isVisible }
}
assert(statsModel.report?.cells.reduce(0) { $0 + $1.count } == 1)
assert(statsModel.report?.cells.reduce(0) { $0 + $1.successCount } == 2)
assert(emeraldReplies.count == 5)
statsWindow.close()
emeraldMenu.openSettings(section: .accounts)
assert(emeraldMenu.accountManagerModel?.monitoredRouteAutomaticChecks == true)
emeraldMenu.setMonitoredRouteAutomaticChecks(false)
assert(!emeraldProbe.enabled && emeraldMenu.accountManagerModel?.monitoredRouteAutomaticChecks == false)
emeraldMenu.accountManagerWindow?.close()
assert(emeraldProbe.snapshot().outageStartedAt == nil, "A monitoring gap invalidates the outage duration")
do {
    emeraldMenu.refreshingQuota = true // Avoid fetching real Codex quota in this fixture.
    defer { emeraldMenu.refreshingQuota = false }
    let fixture = PopoverFixture(host: emeraldMenu.panelHost)
    defer { fixture.close() }
    for (index, key) in ["2", "1"].enumerated() {
        emeraldClock += EmeraldHealthMonitor.manualCooldown
        emeraldProbe.poll()
        fixture.sendKey(key)
        fixture.sendKey("r")
        assert(emeraldReplies.count == 5 + index, "Quota refresh does not send generation requests")
        emeraldMenu.checkEmeraldNow()
        assert(emeraldReplies.count == 6 + index && emeraldProbe.snapshot().phase == .detecting)
        emeraldMenu.checkEmeraldNow()
        assert(emeraldReplies.count == 6 + index, "The existing probe still enforces single flight")
        emeraldReplies.last!(.init(outcome: .completed, httpStatus: 200))
    }
    assert(emeraldMenu.panelModel.data.emerald.health?.checkedAt == emeraldClock)
    emeraldClock += EmeraldHealthMonitor.manualCooldown
    emeraldProbe.poll()
    fixture.sendKey("3")
    fixture.sendKey("r")
    assert(emeraldReplies.count == 7, "Antigravity refresh is scoped to Antigravity")
}
emeraldProbe.stop()
NSStatusBar.system.removeStatusItem(emeraldMenu.item)

do {
    let suite = "LimitArcOptionalMonitor.\(UUID())"
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    let key = MenuApp.monitoredRouteKey
    let legacy = APIConnection(name: "saved-route", host: "first.example", displayName: "Emerald API", healthRevision: "key-1")
    let other = APIConnection(name: "other-route", host: "second.example", displayName: "Second")
    var renamed = legacy
    renamed.displayName = "Team gateway"
    renamed.probeModel = "gpt-6.1-terra"
    renamed.probeReasoningEffort = "low"
    renamed.availableProbeModels = [APIProbeModelOption(id: "gpt-6.1-terra", reasoningLevels: ["none", "low", "medium"])]
    var replacement = other
    replacement.displayName = "Emerald"
    var clock = Date()
    let history = EmeraldHistory()
    let monitor = EmeraldHealthMonitor(preferences: preferences, history: history, now: { clock })
    let app = MenuApp(preferences: preferences, emeraldHealthMonitor: monitor)
    var replies: [(EmeraldHealthMonitor.Result) -> Void] = []
    monitor.start { id, completion in
        assert(id == legacy.name)
        replies.append(completion)
    }
    defer { monitor.stop(); app.accountManagerWindow?.close(); app.statisticsWindow?.close() }

    func assertNoMonitoring(_ app: MenuApp) {
        assert(app.monitoredConnection == nil && app.panelModel.data.emerald.connection == nil)
        assert(DesktopCardSnapshot(popover: app.panelModel.data).monitoredRoute == nil)
        if let model = app.accountManagerModel {
            assert(model.monitoredRouteID.isEmpty)
        }
    }

    assert(preferences.object(forKey: key) == nil)
    assertNoMonitoring(app)
    app.snapshot.apiConnections = [legacy, other]
    app.openAccountManager()
    let manager = app.accountManagerModel!
    assert(preferences.string(forKey: key) == legacy.name && manager.monitoredRouteID == legacy.name)
    assert(!manager.monitoredRouteAutomaticChecks && replies.isEmpty)
    app.snapshot.apiConnections = nil
    assert(preferences.string(forKey: key) == legacy.name, "An unavailable registry does not clear the preference")
    app.snapshot.apiConnections = [renamed, replacement]
    assert(manager.monitoredRouteID == legacy.name && monitor.routeName == legacy.name)
    assert(manager.monitoredProbeModel == "gpt-6.1-terra" && manager.monitoredProbeEffort == "low")
    assert(manager.monitoredProbeModelOptions == renamed.availableProbeModels)
    assert(app.panelModel.data.emerald.connection?.title == renamed.title)
    assert(DesktopCardSnapshot(popover: app.panelModel.data).monitoredRoute?.title == renamed.title)
    assert(replies.isEmpty, "The default does not send generation requests even with a selected monitor")

    manager.onSetMonitoredRouteAutomaticChecks?(true)
    assert(manager.monitoredRouteAutomaticChecks && replies.count == 1)
    replies[0](.init(outcome: .completed, httpStatus: 200))
    let report = history.report(legacy.name, at: clock, weeks: 1, zone: EmeraldReport.defaultZone)
    assert(report?.cells.map(\.successCount).reduce(0, +) == 1)
    manager.onSetMonitoredRouteAutomaticChecks?(false)
    clock += EmeraldHealthMonitor.interval + 1
    monitor.poll()
    assert(!manager.monitoredRouteAutomaticChecks && replies.count == 1)
    assert(!EmeraldHealthMonitor(preferences: preferences).enabled)

    app.showEmeraldStatistics()
    assert(app.statisticsWindow?.title == "Team gateway · 断连统计" && app.statisticsWindow?.isVisible == true)
    app.snapshot.apiConnections = [replacement]
    assert(preferences.string(forKey: key) == "" && manager.monitoredRouteID.isEmpty && monitor.routeName == nil)
    assert(app.statisticsWindow?.isVisible == false)
    assertNoMonitoring(app)
    let retained = history.report(legacy.name, at: clock, weeks: 1, zone: EmeraldReport.defaultZone)
    assert(retained?.cells.map(\.successCount).reduce(0, +) == 1, "Removing a route preserves its history")

    manager.onSelectMonitoredRoute?(replacement.name)
    assert(manager.monitoredRouteID == replacement.name && replies.count == 1)
    manager.onSelectMonitoredRoute?("")
    assertNoMonitoring(app)
    assert(preferences.string(forKey: key) == "")
    let reopened = MenuApp(preferences: preferences)
    reopened.snapshot.apiConnections = [replacement]
    assertNoMonitoring(reopened)

    preferences.removePersistentDomain(forName: suite)
    let unconfigured = MenuApp(preferences: preferences)
    unconfigured.snapshot.apiConnections = []
    assert(preferences.string(forKey: key) == "")
    unconfigured.snapshot.apiConnections = [legacy]
    assertNoMonitoring(unconfigured)
}
print("Optional API monitor checks passed: no selection, stable ID after rename, deletion and explicit clearing, and opt-in probing.")

if let path = ProcessInfo.processInfo.environment["LIMITARC_COLD_START_SNAPSHOT"] {
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    assert(snapshot.cards.isEmpty && snapshot.apiConnections?.isEmpty == true)
    assert(snapshot.targetTime == nil && snapshot.targetTimes == [] && snapshot.targetTimezone != nil)
    assert(snapshot.today?.text == "今日完成 0/0" && snapshot.agyWake?.enabled == false)
    let model = PopoverViewModel(projectRoot: nil)
    model.data.snapshot = snapshot
    assert(model.data.canEditSchedule && model.data.wakeTimes.isEmpty)
    var openedGuide = false
    let host = PopoverHost(model: model, visibleFrame: { NSScreen.main?.visibleFrame })
    model.onAction = { action in
        if case .manageAccounts = action { openedGuide = true }
    }
    let fixture = PopoverFixture(host: host)
    defer { fixture.close() }
    waitForPopover { fixture.scrollView != nil && fixture.view.bounds.width == 368 }
    fixture.click(x: 140, fromTop: fixture.contentTop + 21)
    assert(openedGuide, "The empty Overview links directly to account management")
    assert(DesktopCardLayout.mediumPages(for: DesktopCardSnapshot(popover: model.data), windowWidth: 480)[0].isEmpty)
    let manager = AccountManagerModel()
    assert(manager.apiItems.isEmpty && manager.chatgptItems.isEmpty && !manager.antigravityWakeEnabled)
    print("Cold start passed: backend status without local config, 368 pt Overview, 0+0 desktop card and first account link.")
}

// Account management retains every saved identity and follows changes to the shared snapshot.
do {
    let suite = "LimitArcAccountOrderTests." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    let management = MenuApp(preferences: preferences)
    management.snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8))
    management.snapshot.cards = [
        AccountCard(email: "登录身份待确认", name: "slot-1", state: "enabled"),
        AccountCard(email: "登录身份待确认", name: "slot-2", state: "enabled"),
        AccountCard(email: "third@example.invalid", name: "third", state: "enabled"),
        AccountCard(email: "fourth@example.invalid", name: "fourth", state: "enabled"),
        AccountCard(email: "fourth@example.invalid", name: "other-workspace", state: "enabled"),
    ]
    management.snapshot.currentName = "fourth"
    var workspaces = management.snapshot
    workspaces.cards[3].accountID = "personal-workspace"
    workspaces.cards[4].accountID = "work-workspace"
    assert(workspaces.deduplicatedCards.count == 5,
           "The account manager and switch advisor must retain distinct workspaces for the same email")
    let profileOne = AntigravityProfileSummary(id: "agy-1", email: nil, displayName: nil, effectiveTitle: "Profile 1",
                                              isCurrent: true, lastQuotaSnapshot: nil, lastActiveAt: nil)
    let profileTwo = AntigravityProfileSummary(id: "agy-2", email: nil, displayName: nil, effectiveTitle: "Profile 2",
                                              isCurrent: false, lastQuotaSnapshot: nil, lastActiveAt: nil)
    management.antigravityProfiles = [profileOne, profileTwo]
    assert(management.panelModel.data.codexCards.map(\.name) == ["fourth", "other-workspace", "slot-1", "slot-2", "third"])
    let fixture = PopoverFixture(host: management.panelHost)
    defer { fixture.close() }
    waitForPopover { fixture.moreButtonFrame != nil && fixture.scrollView != nil }
    fixture.chooseMoreItem("设置…")
    waitForPopover { management.accountManagerWindow?.isVisible == true }
    assert(!fixture.host.popover.isShown && management.accountManagerWindow?.isVisible == true,
           "One click dismisses the popover and shows the unified settings window")
    let accounts = management.accountManagerModel!
    defer { management.accountManagerWindow?.close() }
    management.snapshot.targetTimes = ["09:00"]
    assert(accounts.wakeTimes == ["09:00"] && accounts.codexWakePeriods.map(\.time) == ["09:00"])
    management.snapshot.canAddChatGPT = false
    assert(!accounts.canAddChatGPT && accounts.onAddChatGPT != nil,
           "At capacity the account manager still offers OAuth renewal")
    accounts.selectedSection = .accounts
    assert(accounts.accountIDs(in: .chatgpt) == ["fourth", "slot-1", "slot-2", "third"])
    assert(accounts.chatgptItems.first?.isCurrent == true && accounts.chatgptItems.first?.canRemove == false)
    assert(accounts.chatgptItems.last?.canRemove == true)
    assert(accounts.apiItems.count == 1)
    management.snapshot.cards[3].plan = "Free"
    management.snapshot.cards[3].quota = QuotaSnapshot(windows: [
        QuotaWindow(minutes: 10080, remainingPercent: 64, resetsAt: nil),
    ])
    assert(accounts.chatgptItems.first?.plan == "Free" && accounts.chatgptItems.first?.quotaSummary == "每周 64%")
    let weeklyOnly = DesktopCardSnapshot(popover: management.panelModel.data).codexAccounts.first { $0.id == "fourth" }
    assert(weeklyOnly?.fiveHourPercent == nil && weeklyOnly?.weeklyPercent == 64)
    management.snapshot.cards[3].quota = QuotaSnapshot(windows: [
        QuotaWindow(minutes: 43_200, remainingPercent: 37, resetsAt: nil),
    ])
    let free = PopoverQuotaPair(codex: management.panelModel.data.subscription?.quota, now: Date())
    assert(free.reportedPeriods == [.thirtyDay] && free.reportedSummary == "30 天 37%")
    assert(accounts.chatgptItems.first?.quotaSummary == free.reportedSummary)
    assert(management.panelModel.data.lowestQuota(for: .codex, now: Date()).percent == 37)
    accounts.selectedTab = .chatgpt
    let managerWindow = management.accountManagerWindow!
    try savePopoverPreview(managerWindow.contentView!, as: "Account-Manager-Order")

    accounts.onMoveAccount?("fourth", .chatgpt, .up)
    assert(accounts.chatgptItems.first?.id == "fourth")
    accounts.onMoveAccount?("fourth", .chatgpt, .down)
    waitForPopover { accounts.chatgptItems.first?.id == "slot-1" }
    assert(accounts.accountIDs(in: .chatgpt) == ["slot-1", "fourth", "slot-2", "third"])
    assert(accounts.chatgptItems[1].isCurrent && management.snapshot.currentName == "fourth")
    assert(management.panelModel.data.codexCards.map(\.name) == ["slot-1", "other-workspace", "fourth", "slot-2", "third"])
    assert(management.desktopCard.snapshot.codexAccounts.map(\.id) == management.panelModel.data.codexCards.map(\.name))
    assert(management.panelModel.data.quickSwitchChoices(for: .codex).first?.id == "quick-codex-slot-1")

    let extraRoute = APIConnection(name: "z-route", host: "another.example")
    management.snapshot.apiConnections?.append(extraRoute)
    accounts.onMoveAccount?(extraRoute.name, .api, .up)
    assert(accounts.apiItems.first?.id == extraRoute.name)
    assert(management.panelModel.data.apiConnections.first?.name == extraRoute.name)
    assert(management.panelModel.data.quickSwitchChoices(for: .codex).first { $0.id.hasPrefix("quick-api-") }?.id == "quick-api-z-route")
    accounts.onMoveAccount?(profileTwo.id, .antigravity, .up)
    assert(accounts.accountIDs(in: .antigravity) == [profileTwo.id, profileOne.id])
    assert(management.panelModel.data.antigravityProfiles.map(\.id) == [profileTwo.id, profileOne.id])
    assert(management.panelModel.data.quickSwitchChoices(for: .antigravity).map(\.current) == [false, true])

    let firstSlot = management.snapshot.cards.removeFirst()
    assert(accounts.chatgptItems.count == 3 && accounts.chatgptItems.first?.id == "fourth")
    management.snapshot.cards.append(firstSlot)
    assert(accounts.chatgptItems.first?.id == firstSlot.name, "A returning account keeps its manually assigned position")
    management.snapshot.cards.insert(AccountCard(email: "new@example.invalid", name: "a-new", state: "enabled"), at: 0)
    assert(accounts.chatgptItems.last?.id == "a-new", "New accounts are appended")

    let reopened = MenuApp(preferences: UserDefaults(suiteName: suite)!)
    reopened.antigravityProfiles = [profileOne, profileTwo]
    reopened.snapshot = management.snapshot
    assert(reopened.panelModel.data.codexCards.map(\.name) == management.panelModel.data.codexCards.map(\.name))
    assert(reopened.panelModel.data.apiConnections.map(\.name) == accounts.accountIDs(in: .api))
    assert(reopened.panelModel.data.antigravityProfiles.map(\.id) == accounts.accountIDs(in: .antigravity))
}
print("Emerald statistics and unified account management checks passed.")

var antigravityChecksFinished = false
var antigravityCheckError: Error?
Task { @MainActor in
    do {
        try await checkAntigravityMenu(codex: JSONDecoder().decode(Snapshot.self, from: Data(sample.utf8)))
    } catch { antigravityCheckError = error }
    antigravityChecksFinished = true
}
let antigravityChecksDeadline = Date(timeIntervalSinceNow: 30)
while !antigravityChecksFinished && Date() < antigravityChecksDeadline {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
}
assert(antigravityChecksFinished, "Antigravity menu checks did not complete")
if let antigravityCheckError { fatalError("Antigravity menu checks failed: \(antigravityCheckError)") }

NSStatusBar.system.removeStatusItem(menu.item)
testPreferences.removePersistentDomain(forName: prefsName)
