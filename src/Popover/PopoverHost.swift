import AppKit
import SwiftUI

final class PopoverHost: NSObject, NSPopoverDelegate, NSMenuDelegate {
    static let preferredWidth: CGFloat = 368
    static let maximumHeight: CGFloat = 532

    let popover = NSPopover()
    private let model: PopoverViewModel
    private let visibleFrame: () -> NSRect?
    private let materialView = NSVisualEffectView()
    private lazy var emailHelp = PopoverEmailHelp(surface: materialView)
    private weak var anchor: NSView?
    private var fittingHeight: CGFloat = 390
    private var resizeQueued = false
    private var keyAndClickMonitor: Any?
    private var outsideClickMonitor: Any?
    private var clockTimer: Timer?
    private var trackedMenu: NSMenu?
    private var menuIsTracking = false
    private var selectedMenuCommand: MenuCommand?
    private weak var settingsAnchor: NSView?
    var onPresented: () -> Void = {}

    private enum MenuCommand: Int {
        case accountManager, wakeSettings, wakeRecords, statistics, settings, quit
    }

    init(model: PopoverViewModel, visibleFrame: @escaping () -> NSRect?) {
        self.model = model
        self.visibleFrame = visibleFrame
        super.init()

        materialView.material = .popover
        materialView.blendingMode = .withinWindow
        materialView.state = .active
        materialView.frame = NSRect(x: 0, y: 0, width: Self.preferredWidth, height: fittingHeight)

        let hostingView = NSHostingView(rootView: PopoverView(
            model: model,
            showMoreMenu: { [weak self] in self?.showMoreMenu(from: $0) },
            contentHeightChanged: { [weak self] in self?.scheduleResize($0) }
        ).environment(\.popoverEmailHelp, emailHelp))
        hostingView.frame = materialView.bounds
        hostingView.autoresizingMask = [.width, .height]
        materialView.addSubview(hostingView)

        let controller = NSViewController()
        controller.view = materialView
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = controller
        synchronizeSize()
    }

    deinit { stopMonitoring() }

    func show(anchoredTo view: NSView) {
        anchor = view
        model.now = Date()
        synchronizeSize()
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        materialView.window?.makeKey()
    }

    func close() {
        guard !menuIsTracking else { return }
        if popover.isShown { popover.close() }
        stopMonitoring()
    }

    func synchronizeSize() {
        guard !menuIsTracking else { return }
        let screen = visibleFrame()
        let width = min(Self.preferredWidth, max(1, (screen?.width ?? Self.preferredWidth + 16) - 16))
        let limit = min(Self.maximumHeight, max(1, (screen?.height ?? Self.maximumHeight + 36) - 36))
        if model.width != width { model.width = width }
        if model.heightLimit != limit { model.heightLimit = limit }
        // The view reports its full height, including the rows inside the scroll viewport.
        let size = NSSize(width: width, height: min(limit, ceil(fittingHeight)))
        if popover.contentSize != size {
            // AppKit animates size changes while the transient popover is visible.
            popover.contentSize = size
        }
    }

    private func scheduleResize(_ height: CGFloat) {
        fittingHeight = height
        guard !resizeQueued else { return }
        resizeQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            resizeQueued = false
            synchronizeSize()
        }
    }

    func showMenu(_ menu: NSMenu) {
        guard let settingsAnchor else { return }
        trackMenu(menu, from: settingsAnchor)
    }

    private func showMoreMenu(from button: NSView) {
        guard trackedMenu == nil else { return }
        let menu = NSMenu()
        menu.identifier = NSUserInterfaceItemIdentifier("popover-more-menu")
        menu.autoenablesItems = false

        func add(_ title: String, _ command: MenuCommand, enabled: Bool = true, key: String = "") {
            let item = menu.addItem(withTitle: title, action: #selector(chooseMenuItem(_:)), keyEquivalent: key)
            item.target = self
            item.tag = command.rawValue
            item.isEnabled = enabled
        }

        add("打开账号管理设置…", .accountManager)
        add("定时与自动唤醒…", .wakeSettings)
        add("唤醒记录", .wakeRecords, enabled: model.data.canReadRecords)
        if model.data.emerald.connection != nil { add("断连统计与仪表盘", .statistics) }
        menu.addItem(.separator())
        add("更多设置…", .settings)
        menu.addItem(.separator())
        add("退出 \(AppBrand.name)", .quit, key: "q")

        selectedMenuCommand = nil
        trackMenu(menu, from: button)
        guard let command = selectedMenuCommand else { return }
        selectedMenuCommand = nil
        // Change the SwiftUI page or open another window after AppKit finishes dispatching the menu event.
        DispatchQueue.main.async { [weak self, weak button] in
            guard let self else { return }
            switch command {
            case .accountManager: model.onAction(.manageAccounts)
            case .wakeSettings:
                guard popover.isShown else { return }
                model.open(.wakeSettings)
            case .wakeRecords:
                guard popover.isShown else { return }
                model.showRecords()
            case .statistics: model.onAction(.statistics)
            case .settings:
                guard popover.isShown, let button else { return }
                settingsAnchor = button
                defer { settingsAnchor = nil }
                model.onAction(.moreSettings)
            case .quit: model.onAction(.quit)
            }
        }
    }

    @objc private func chooseMenuItem(_ item: NSMenuItem) {
        selectedMenuCommand = MenuCommand(rawValue: item.tag)
    }

    private func trackMenu(_ menu: NSMenu, from button: NSView) {
        guard trackedMenu == nil, popover.isShown, let window = materialView.window, button.window === window else { return }
        let behavior = popover.behavior
        let delegate = menu.delegate
        trackedMenu = menu
        menuIsTracking = true
        menu.delegate = self
        // Menu tracking temporarily owns focus and input outside the popover window.
        popover.behavior = .applicationDefined
        defer {
            trackedMenu = nil
            menuIsTracking = false
            menu.delegate = delegate
            popover.behavior = behavior
            if popover.isShown {
                synchronizeSize()
                materialView.window?.makeKey()
            }
        }

        let bounds = button.bounds
        let x = button.userInterfaceLayoutDirection == .rightToLeft ? bounds.minX + menu.size.width : bounds.maxX - menu.size.width
        let y = button.isFlipped ? bounds.maxY : bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: button)
    }

    func menuDidClose(_ menu: NSMenu) {
        if trackedMenu === menu { menuIsTracking = false }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        !menuIsTracking
    }

    func popoverDidShow(_ notification: Notification) {
        stopMonitoring()
        keyAndClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            guard let self else { return event }
            return handleEvent(event)
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in self?.close() }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak model] _ in model?.now = Date() }
        clockTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        onPresented()
    }

    func popoverDidClose(_ notification: Notification) {
        guard !popover.isShown else { return }
        stopMonitoring()
        model.open(.main)
    }

    private func stopMonitoring() {
        emailHelp.dismiss()
        if let keyAndClickMonitor { NSEvent.removeMonitor(keyAndClickMonitor) }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        keyAndClickMonitor = nil
        outsideClickMonitor = nil
        clockTimer?.invalidate()
        clockTimer = nil
    }

    func handleEvent(_ event: NSEvent) -> NSEvent? {
        guard !menuIsTracking, popover.isShown, let window = materialView.window else { return event }
        emailHelp.dismiss()
        if event.type == .scrollWheel { return event }
        guard event.type == .keyDown else {
            if event.window !== window && (event.window == nil || event.window !== anchor?.window) { close() }
            return event
        }
        guard (event.window ?? NSApp.keyWindow) === window else { return event }
        let modifiers = event.modifierFlags.intersection([.shift, .command, .option, .control])
        if event.keyCode == 53, modifiers.isEmpty {
            if model.selection.page == .main { close() }
            else { model.open(.main) }
            return nil
        }
        guard modifiers == .command, let key = event.charactersIgnoringModifiers?.lowercased() else { return event }
        if let index = Int(key), let tile = PopoverTile(rawValue: index) {
            model.select(tile)
            return nil
        }
        switch key {
        case "r": model.refresh()
        case "q": model.onAction(.quit)
        case ",": model.onAction(.manageAccounts)
        default: return event
        }
        return nil
    }
}
