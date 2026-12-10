import AppKit
import SwiftUI

enum DesktopCardMode: String, CaseIterable {
    case floatingOrb, desktop, floatingCard

    var title: String {
        switch self {
        case .floatingOrb: return "悬浮球"
        case .desktop: return "贴合桌面"
        case .floatingCard: return "常驻置顶"
        }
    }

    var level: NSWindow.Level {
        self == .desktop ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1) : .floating
    }
}

enum DesktopCardSize: String, CaseIterable {
    case small, medium

    var title: String { self == .small ? "小卡片" : "中卡片" }
    var frameSize: NSSize { NSSize(width: self == .small ? 240 : 480, height: 212) }
}

enum DesktopOrbTriggerMode: String, CaseIterable {
    case click, hover

    var title: String { self == .click ? "点击展开" : "悬停展开" }

    static func isDrag(from start: NSPoint, to end: NSPoint) -> Bool {
        hypot(end.x - start.x, end.y - start.y) >= 4
    }
}

final class DesktopCardController: NSObject, NSMenuDelegate {
    private static let modeKey = "desktopCardMode"
    private static let sizeKey = "desktopCardSize"
    private static let hiddenKey = "desktopCardHidden"
    private static let lockedKey = "desktopCardLocked"
    private static let cardPositionKey = "desktopCardPosition"
    private static let orbPositionKey = "desktopOrbPosition"
    private static let opacityKey = "cardOpacity"
    private static let restoreOpacityKey = "restoreOpacityOnHover"
    private static let orbTriggerKey = "orbTriggerMode"
    private static let orbDisplayTargetKey = "orbDisplayTarget"
    private static let antigravityPoolKey = "desktopAntigravityPool"
    private static let defaultOpacity = 0.85
    private static let opacityPresets = [100, 85, 70, 55, 40]
    // The saved position is the top-left anchor of the original 46 pt window.
    private static let orbAnchorOffset: CGFloat = 23

    private enum HoverTransition {
        case expand, collapse

        var delay: TimeInterval { self == .expand ? 0.25 : 0.30 }
    }

    private let preferences: UserDefaults
    private let refresh: () -> Void
    private let switchAccount: (DesktopCardTab, String) -> Void
    private let openStatistics: () -> Void
    private let openAccountManager: () -> Void
    private let visibleAccountsChanged: () -> Void
    private let onAntigravityPoolChanged: () -> Void
    private let onSettingsChanged: () -> Void
    private let mouseLocation: () -> NSPoint
    private let open: (DesktopCardTab) -> Void
    private var cardPanel: DesktopWidgetPanel?
    private var orbPanel: DesktopWidgetPanel?
    private var hoverTimer: Timer?
    private var pendingTransition: HoverTransition?
    private var orbPressed = false
    private var hoverBlockedUntilExit = false
    private(set) var orbPinned = false
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    var isMonitoringOutsideClicks: Bool { localClickMonitor != nil }
    private weak var draggingPanel: DesktopWidgetPanel?
    private var opacityTargets: [ObjectIdentifier: Double] = [:]
    private let opacityMenus = NSHashTable<NSMenu>.weakObjects()
    private let triggerMenus = NSHashTable<NSMenu>.weakObjects()
    private let targetMenus = NSHashTable<NSMenu>.weakObjects()
    private let antigravityPoolMenus = NSHashTable<NSMenu>.weakObjects()
    private var trackedMenus: Set<ObjectIdentifier> = []
    private(set) var snapshot = DesktopCardSnapshot.empty
    private var antigravityEmail: String?
    private(set) var pageIndex = 0
    private var page = DesktopCardPage()
    var visiblePage: DesktopCardPage { cardPanel?.isVisible == true ? page : DesktopCardPage() }
    private(set) var mode: DesktopCardMode
    private(set) var size: DesktopCardSize
    private(set) var isHidden: Bool
    private(set) var isLocked: Bool
    private(set) var cardOpacity: Double
    private(set) var restoreOpacityOnHover: Bool
    private(set) var orbTriggerMode: DesktopOrbTriggerMode
    private(set) var orbDisplayTarget: DesktopOrbDisplayTarget
    private(set) var antigravityPool: DesktopAntigravityPool
    private var orbSources: [DesktopOrbCandidate] = []
    private var deferredOrbRender = false
    private(set) var orbPresentation = DesktopOrbPresentation(snapshot: .empty, target: .auto, sources: [])

    init(preferences: UserDefaults, refresh: @escaping () -> Void = {},
         switchAccount: @escaping (DesktopCardTab, String) -> Void = { _, _ in },
         openStatistics: @escaping () -> Void = { (NSApp.delegate as? MenuApp)?.showEmeraldStatistics() },
         openAccountManager: @escaping () -> Void = {},
         visibleAccountsChanged: @escaping () -> Void = {},
         onAntigravityPoolChanged: @escaping () -> Void = {},
         onSettingsChanged: @escaping () -> Void = {},
         mouseLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         open: @escaping (DesktopCardTab) -> Void) {
        self.preferences = preferences
        self.refresh = refresh
        self.switchAccount = switchAccount
        self.openStatistics = openStatistics
        self.openAccountManager = openAccountManager
        self.visibleAccountsChanged = visibleAccountsChanged
        self.onAntigravityPoolChanged = onAntigravityPoolChanged
        self.onSettingsChanged = onSettingsChanged
        self.mouseLocation = mouseLocation
        self.open = open
        let saved = preferences.string(forKey: Self.modeKey)
        mode = saved.flatMap(DesktopCardMode.init) ?? .floatingOrb
        size = preferences.string(forKey: Self.sizeKey).flatMap(DesktopCardSize.init)
            ?? saved.flatMap(DesktopCardSize.init) ?? .medium
        isHidden = preferences.object(forKey: Self.hiddenKey) as? Bool ?? (saved == "hidden")
        isLocked = preferences.bool(forKey: Self.lockedKey)
        cardOpacity = Self.clampedOpacity(preferences.object(forKey: Self.opacityKey) as? Double ?? Self.defaultOpacity)
        restoreOpacityOnHover = preferences.object(forKey: Self.restoreOpacityKey) as? Bool ?? true
        orbTriggerMode = preferences.string(forKey: Self.orbTriggerKey).flatMap(DesktopOrbTriggerMode.init) ?? .click
        orbDisplayTarget = preferences.string(forKey: Self.orbDisplayTargetKey).flatMap(DesktopOrbDisplayTarget.init) ?? .auto
        antigravityPool = preferences.string(forKey: Self.antigravityPoolKey).flatMap(DesktopAntigravityPool.init) ?? .gemini
        super.init()
        updateOrb()
    }

    deinit {
        hoverTimer?.invalidate()
        stopOutsideClickMonitors()
    }

    func update(_ snapshot: DesktopCardSnapshot, orbCandidates: [DesktopOrbCandidate]? = nil,
                antigravityEmail: String? = nil) {
        let changed = !snapshot.hasSameContent(as: self.snapshot) || self.antigravityEmail != antigravityEmail
        let previous = visiblePage
        self.snapshot = snapshot
        self.antigravityEmail = antigravityEmail
        orbSources = orbCandidates ?? snapshot.orbCandidates
        updateOrb()
        if changed, let card = cardPanel, card.isVisible {
            renderCard(card)
            notifyVisibleAccountsChanged(from: previous)
        }
    }

    private func updateOrb() {
        let next = DesktopOrbPresentation(snapshot: snapshot, target: orbDisplayTarget, sources: orbSources,
                                          antigravityPool: antigravityPool)
        guard next != orbPresentation else { return }
        orbPresentation = next
        if let orb = orbPanel { renderOrb(orb) }
    }

    private func renderOrb(_ orb: DesktopWidgetPanel) {
        deferredOrbRender = orbPressed
        guard !orbPressed else { return }
        orb.host.rootView = AnyView(DesktopQuotaOrb(presentation: orbPresentation))
        orb.host.toolTip = orbPresentation.tooltip
        let layout = orbPresentation.layout
        if orb.orbLayout != layout {
            let center = NSPoint(x: orb.frame.midX, y: orb.frame.midY)
            orb.setOrbLayout(layout)
            positionOrb(orb, centeredAt: center)
            if cardPanel?.isVisible == true { expand() }
            reconcileHover()
        }
    }

    func show() {
        let previous = visiblePage
        close()
        guard !isHidden else { return }
        if mode == .floatingOrb {
            let orb = orbPanel ?? makePanel(isOrb: true)
            orbPanel = orb
            if deferredOrbRender { renderOrb(orb) }
            placeOrb(orb)
            updateOpacity(for: orb, pointer: mouseLocation(), animated: false)
            orb.orderFrontRegardless()
            reconcileHover()
        } else {
            let panel = prepareCard()
            place(panel, size: size.frameSize, key: Self.cardPositionKey)
            renderCard(panel)
            updateOpacity(for: panel, pointer: mouseLocation(), animated: false)
            panel.orderFrontRegardless()
            notifyVisibleAccountsChanged(from: previous)
        }
    }

    func close() {
        stopHoverTimer()
        orbPressed = false
        hoverBlockedUntilExit = false
        draggingPanel = nil
        orbPanel?.orderOut(nil)
        collapse()
    }

    func screenConfigurationChanged() {
        if let orb = orbPanel, orb.isVisible {
            clamp(orb)
            if cardPanel?.isVisible == true { expand() }
            reconcileHover()
        } else if let card = cardPanel, card.isVisible {
            let previous = visiblePage
            clamp(card)
            renderCard(card)
            notifyVisibleAccountsChanged(from: previous)
            reconcileHover()
        }
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu(title: "桌面卡片")
        menu.delegate = self
        for choice in DesktopCardMode.allCases {
            addItem(choice.title, to: menu, action: #selector(changeMode(_:)),
                    checked: choice == mode && !isHidden, value: choice.rawValue)
        }
        menu.addItem(.separator())
        for choice in DesktopCardSize.allCases {
            addItem(choice.title, to: menu, action: #selector(changeSize(_:)),
                    checked: choice == size, value: choice.rawValue)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "悬浮球展开方式", action: nil, keyEquivalent: "").submenu = triggerMenu()
        menu.addItem(withTitle: "球面显示", action: nil, keyEquivalent: "").submenu = orbTargetMenu()
        menu.addItem(withTitle: "Antigravity 显示池", action: nil, keyEquivalent: "").submenu = antigravityPoolMenu()
        menu.addItem(withTitle: "不透明度", action: nil, keyEquivalent: "").submenu = opacityMenu()
        addItem("锁定位置", to: menu, action: #selector(toggleLock), checked: isLocked)
        addItem("立即刷新", to: menu, action: #selector(refreshNow))
        addItem("隐藏", to: menu, action: #selector(toggleHidden), checked: isHidden)
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        trackedMenus.insert(ObjectIdentifier(menu))
        reconcileHover()
    }

    func menuDidClose(_ menu: NSMenu) {
        trackedMenus.remove(ObjectIdentifier(menu))
        reconcileHover()
    }

    private func addItem(_ title: String, to menu: NSMenu, action: Selector,
                         checked: Bool = false, value: Any? = nil) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        item.state = checked ? .on : .off
    }

    private func opacityMenu() -> NSMenu {
        let menu = NSMenu(title: "不透明度")
        menu.delegate = self
        for percent in Self.opacityPresets {
            addItem("\(percent)%", to: menu, action: #selector(changeOpacity(_:)), value: Double(percent) / 100)
        }
        menu.addItem(.separator())
        addItem("悬停时恢复 100%", to: menu, action: #selector(toggleRestoreOpacity))
        opacityMenus.add(menu)
        syncOpacityMenu(menu)
        return menu
    }

    private func triggerMenu() -> NSMenu {
        let menu = NSMenu(title: "悬浮球展开方式")
        menu.delegate = self
        for choice in DesktopOrbTriggerMode.allCases {
            addItem(choice.title, to: menu, action: #selector(changeOrbTrigger(_:)),
                    checked: choice == orbTriggerMode, value: choice.rawValue)
        }
        triggerMenus.add(menu)
        return menu
    }

    private func orbTargetMenu() -> NSMenu {
        let menu = NSMenu(title: "球面显示")
        menu.delegate = self
        for choice in DesktopOrbDisplayTarget.allCases {
            addItem(choice.title, to: menu, action: #selector(changeOrbTarget(_:)),
                    checked: choice == orbDisplayTarget, value: choice.rawValue)
        }
        targetMenus.add(menu)
        return menu
    }

    @objc private func changeOrbTarget(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let choice = DesktopOrbDisplayTarget(rawValue: raw) else { return }
        setOrbDisplayTarget(choice)
    }

    func setOrbDisplayTarget(_ choice: DesktopOrbDisplayTarget) {
        guard choice != orbDisplayTarget else { return }
        orbDisplayTarget = choice
        preferences.set(choice.rawValue, forKey: Self.orbDisplayTargetKey)
        for menu in targetMenus.allObjects {
            for item in menu.items { item.state = (item.representedObject as? String == choice.rawValue) ? .on : .off }
        }
        updateOrb()
        onSettingsChanged()
    }

    private func antigravityPoolMenu() -> NSMenu {
        let menu = NSMenu(title: "Antigravity 显示池")
        menu.delegate = self
        for choice in DesktopAntigravityPool.allCases {
            addItem(choice.title, to: menu, action: #selector(chooseAntigravityPool(_:)),
                    checked: choice == antigravityPool, value: choice.rawValue)
        }
        antigravityPoolMenus.add(menu)
        return menu
    }

    @objc private func chooseAntigravityPool(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let choice = DesktopAntigravityPool(rawValue: raw) else { return }
        setAntigravityPool(choice)
    }

    func setAntigravityPool(_ choice: DesktopAntigravityPool) {
        guard choice != antigravityPool else { return }
        antigravityPool = choice
        preferences.set(choice.rawValue, forKey: Self.antigravityPoolKey)
        for menu in antigravityPoolMenus.allObjects {
            for item in menu.items { item.state = (item.representedObject as? String == choice.rawValue) ? .on : .off }
        }
        updateOrb()
        if let panel = cardPanel, panel.isVisible { renderCard(panel) }
        onAntigravityPoolChanged()
        onSettingsChanged()
    }

    @objc private func changeOrbTrigger(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let choice = DesktopOrbTriggerMode(rawValue: raw) else { return }
        setOrbTriggerMode(choice)
    }

    func setOrbTriggerMode(_ choice: DesktopOrbTriggerMode) {
        guard choice != orbTriggerMode else { return }
        orbTriggerMode = choice
        preferences.set(choice.rawValue, forKey: Self.orbTriggerKey)
        for menu in triggerMenus.allObjects {
            for item in menu.items { item.state = (item.representedObject as? String == choice.rawValue) ? .on : .off }
        }
        if mode == .floatingOrb {
            collapse()
            reconcileHover()
        }
        onSettingsChanged()
    }

    private func syncOpacityMenu(_ menu: NSMenu) {
        for item in menu.items {
            if item.action == #selector(changeOpacity(_:)) {
                item.state = item.representedObject as? Double == cardOpacity ? .on : .off
            } else if item.action == #selector(toggleRestoreOpacity) {
                item.state = restoreOpacityOnHover ? .on : .off
            }
        }
    }

    private static func clampedOpacity(_ opacity: Double) -> Double {
        opacity.isNaN ? defaultOpacity : min(1, max(0.35, opacity))
    }

    @objc private func changeOpacity(_ item: NSMenuItem) {
        guard let opacity = item.representedObject as? Double else { return }
        setCardOpacity(opacity)
    }

    func setCardOpacity(_ opacity: Double) {
        let next = Self.clampedOpacity(opacity)
        guard abs(next - cardOpacity) > 0.0001 else { return }
        cardOpacity = next
        preferences.set(cardOpacity, forKey: Self.opacityKey)
        opacityMenus.allObjects.forEach(syncOpacityMenu)
        reconcileHover()
        onSettingsChanged()
    }

    @objc private func toggleRestoreOpacity() {
        setRestoreOpacityOnHover(!restoreOpacityOnHover)
    }

    func setRestoreOpacityOnHover(_ restore: Bool) {
        guard restore != restoreOpacityOnHover else { return }
        restoreOpacityOnHover = restore
        preferences.set(restoreOpacityOnHover, forKey: Self.restoreOpacityKey)
        opacityMenus.allObjects.forEach(syncOpacityMenu)
        reconcileHover()
        onSettingsChanged()
    }

    @objc private func changeMode(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let choice = DesktopCardMode(rawValue: raw) else { return }
        setMode(choice)
    }

    func setMode(_ choice: DesktopCardMode) {
        guard choice != mode || isHidden else { return }
        mode = choice
        isHidden = false
        saveDisplayPreferences()
        show()
        onSettingsChanged()
    }

    @objc private func changeSize(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let choice = DesktopCardSize(rawValue: raw) else { return }
        setSize(choice)
    }

    func setSize(_ choice: DesktopCardSize) {
        guard choice != size else { return }
        size = choice
        pageIndex = 0
        saveDisplayPreferences()
        if mode != .floatingOrb { show() }
        else if cardPanel?.isVisible == true { expand() }
        onSettingsChanged()
    }

    @objc private func toggleLock() {
        setLocked(!isLocked)
    }

    func setLocked(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        preferences.set(isLocked, forKey: Self.lockedKey)
        onSettingsChanged()
    }

    @objc private func refreshNow() { refresh() }

    @objc private func toggleHidden() {
        setHidden(!isHidden)
    }

    func setHidden(_ hidden: Bool) {
        guard hidden != isHidden else { return }
        isHidden = hidden
        saveDisplayPreferences()
        show()
        onSettingsChanged()
    }

    private func saveDisplayPreferences() {
        preferences.set(mode.rawValue, forKey: Self.modeKey)
        preferences.set(size.rawValue, forKey: Self.sizeKey)
        preferences.set(isHidden, forKey: Self.hiddenKey)
    }

    private func pages(for width: CGFloat) -> [DesktopCardPage] {
        size == .small ? [DesktopCardLayout.smallPage(for: snapshot)]
            : DesktopCardLayout.mediumPages(for: snapshot, windowWidth: width)
    }

    private func renderCard(_ panel: DesktopWidgetPanel) {
        let pages = pages(for: panel.frame.width)
        pageIndex = min(pageIndex, pages.count - 1)
        page = pages[pageIndex]
        let interactive = mode == .floatingOrb
        let choose: ((DesktopCardTab) -> Void)? = interactive ? { [weak self] tab in self?.showAccounts(for: tab) } : nil
        panel.host.rootView = AnyView(DesktopQuotaCard(isMedium: size == .medium, snapshot: snapshot, page: page,
                                                       pageIndex: pageIndex, pageCount: pages.count, open: open,
                                                       switchAccount: switchAccount, openStatistics: openStatistics,
                                                       openAccountManager: openAccountManager,
                                                       changePage: { [weak self] in self?.changePage($0) },
                                                       antigravityPool: antigravityPool,
                                                       antigravityEmail: antigravityEmail,
                                                       showAccounts: choose))
    }

    private func changePage(_ index: Int) {
        guard let panel = cardPanel, panel.isVisible, pages(for: panel.frame.width).indices.contains(index),
              pageIndex != index else { return }
        let previous = visiblePage
        pageIndex = index
        renderCard(panel)
        notifyVisibleAccountsChanged(from: previous)
    }

    private func notifyVisibleAccountsChanged(from previous: DesktopCardPage) {
        guard !page.isEmpty,
              previous.codex.map(\.id) != page.codex.map(\.id)
                  || previous.antigravity.map(\.id) != page.antigravity.map(\.id)
                  || previous.antigravityPools.map(\.id) != page.antigravityPools.map(\.id) else { return }
        visibleAccountsChanged()
    }

    private func showAccounts(for tab: DesktopCardTab) {
        guard tab == .codex else {
            if tab == .antigravity { open(.antigravity) }
            return
        }
        let accounts = snapshot.codexAccounts
        guard !accounts.isEmpty else { open(tab); return }
        let menu = NSMenu()
        menu.identifier = NSUserInterfaceItemIdentifier("limitarc-desktop-account-menu")
        menu.delegate = self
        for account in accounts {
            addItem(account.name, to: menu, action: #selector(chooseAccount(_:)),
                    checked: account.isCurrent, value: AccountChoice(tab: tab, id: account.id, current: account.isCurrent))
        }
        menu.popUp(positioning: nil, at: mouseLocation(), in: nil)
    }

    private struct AccountChoice {
        let tab: DesktopCardTab
        let id: String
        let current: Bool
    }

    @objc private func chooseAccount(_ item: NSMenuItem) {
        guard let account = item.representedObject as? AccountChoice else { return }
        if account.current { open(account.tab) }
        else { switchAccount(account.tab, account.id) }
    }

    private func prepareCard() -> DesktopWidgetPanel {
        let panel = cardPanel ?? makePanel(isOrb: false)
        cardPanel = panel
        panel.level = mode.level
        panel.usesNativeClicks = mode == .floatingOrb
        return panel
    }

    private func makePanel(isOrb: Bool) -> DesktopWidgetPanel {
        let view = isOrb ? AnyView(DesktopQuotaOrb(presentation: orbPresentation)) : AnyView(EmptyView())
        let panel = DesktopWidgetPanel(rootView: view, orbLayout: isOrb ? orbPresentation.layout : nil)
        if isOrb { panel.host.toolTip = orbPresentation.tooltip }
        panel.level = mode.level
        panel.tracking.onPointerChanged = { [weak self] in self?.reconcileHover() }
        panel.makeMenu = { [weak self] in self?.settingsMenu() }
        panel.canDrag = { [weak self] in self?.isLocked == false }
        panel.onClick = { [weak self, weak panel] point in
            guard let self, let panel else { return }
            if isOrb { toggleOrbCard(); return }
            if DesktopCardActionRegion.dispatch(in: panel.host, windowPoint: point) { return }
            if size == .small || page.isEmpty || point.y >= panel.frame.height - 33 { open(.overview) }
            else if page.hasBothServices {
                let contentWidth = panel.frame.width - DesktopCardLayout.mediumInsets
                let leftWidth = DesktopCardLayout.codexColumnWidth(for: page, contentWidth: contentWidth)
                open(point.x < DesktopCardLayout.mediumInsets / 2 + leftWidth + DesktopCardLayout.columnGap
                     ? .codex : .antigravity)
            } else { open(page.codex.isEmpty ? .antigravity : .codex) }
        }
        panel.onDragEnd = { [weak self, weak panel] in
            guard let self, let panel else { return }
            let previous = visiblePage
            let width = panel.frame.width
            clamp(panel)
            if !isOrb && width != panel.frame.width {
                renderCard(panel)
                notifyVisibleAccountsChanged(from: previous)
            }
            let anchor = isOrb ? NSPoint(x: panel.frame.midX - Self.orbAnchorOffset, y: panel.frame.midY + Self.orbAnchorOffset)
                               : NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
            let key = isOrb ? Self.orbPositionKey : Self.cardPositionKey
            preferences.set(NSStringFromPoint(anchor), forKey: key)
        }
        panel.onPressChanged = { [weak self, weak panel] pressed in
            guard let self, let panel else { return }
            if isOrb {
                orbPressed = pressed
                if !pressed && deferredOrbRender { renderOrb(panel) }
            }
            if !pressed && draggingPanel === panel { draggingPanel = nil }
            reconcileHover()
        }
        panel.onDragStart = { [weak self, weak panel] in
            guard let self, let panel else { return }
            if isOrb { hoverBlockedUntilExit = true }
            guard !isLocked else { return }
            draggingPanel = panel
            setOpacity(of: panel, to: 1, animated: false)
            if isOrb { collapse() }
            reconcileHover()
        }
        return panel
    }

    private func place(_ panel: NSPanel, size: NSSize, key: String) {
        let saved = preferences.string(forKey: key).map(NSPointFromString)
        guard let bounds = screenBounds(near: saved) else { return }
        let anchor = saved ?? NSPoint(x: bounds.minX + 24, y: bounds.maxY - 24)
        let proposed = NSRect(x: anchor.x, y: anchor.y - size.height, width: size.width, height: size.height)
        panel.setFrame(DesktopOrbPlacement.clamped(proposed, to: bounds), display: false)
    }

    private func placeOrb(_ orb: DesktopWidgetPanel) {
        let saved = preferences.string(forKey: Self.orbPositionKey).map(NSPointFromString)
        guard let bounds = screenBounds(near: saved) else { return }
        let anchor = saved ?? NSPoint(x: bounds.minX + 24, y: bounds.maxY - 24)
        positionOrb(orb, centeredAt: NSPoint(x: anchor.x + Self.orbAnchorOffset, y: anchor.y - Self.orbAnchorOffset))
    }

    private func positionOrb(_ orb: DesktopWidgetPanel, centeredAt center: NSPoint) {
        guard let layout = orb.orbLayout, let bounds = screenBounds(near: center) else { return }
        let size = layout.windowSize
        let proposed = NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                              width: size.width, height: size.height)
        orb.setFrame(DesktopOrbPlacement.clamped(proposed, to: bounds), display: true)
    }

    private func clamp(_ panel: NSPanel) {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let orb = orbPanel, panel === orb {
            positionOrb(orb, centeredAt: center)
            return
        }
        guard let bounds = screenBounds(near: center) else { return }
        let desired = size.frameSize
        let topLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        let proposed = NSRect(x: topLeft.x, y: topLeft.y - desired.height, width: desired.width, height: desired.height)
        panel.setFrame(DesktopOrbPlacement.clamped(proposed, to: bounds), display: true)
    }

    private func screenBounds(near point: NSPoint?) -> NSRect? {
        let screens = NSScreen.screens
        guard let point else { return screens.first?.visibleFrame }
        if let screen = screens.first(where: { $0.frame.contains(point) }) { return screen.visibleFrame }
        func distance(to frame: NSRect) -> CGFloat {
            let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
            let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
            return dx * dx + dy * dy
        }
        return screens.min { distance(to: $0.frame) < distance(to: $1.frame) }?.visibleFrame
    }

    private func expand() {
        guard let orb = orbPanel, orb.isVisible, let layout = orb.orbLayout else { return }
        let anchor = layout.bodyRect(in: orb.frame)
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        guard let bounds = screenBounds(near: center) else { return }
        let previous = visiblePage
        let card = prepareCard()
        card.setFrame(DesktopOrbPlacement.expandedFrame(orb: anchor, size: size.frameSize, in: bounds), display: true)
        renderCard(card)
        if !card.isVisible {
            setOpacity(of: card, to: 1, animated: false)
            card.orderFrontRegardless()
            orb.order(.above, relativeTo: card.windowNumber)
        }
        notifyVisibleAccountsChanged(from: previous)
        updateOutsideClickMonitors()
    }

    private func toggleOrbCard() {
        if orbTriggerMode == .click ? cardPanel?.isVisible == true : orbPinned {
            hoverBlockedUntilExit = true
            collapse()
        } else {
            orbPinned = orbTriggerMode == .hover
            stopHoverTimer()
            expand()
        }
    }

    private func collapse() {
        orbPinned = false
        cardPanel?.orderOut(nil)
        stopHoverTimer()
        stopOutsideClickMonitors()
    }

    private func updateOutsideClickMonitors() {
        guard cardPanel?.isVisible == true, orbTriggerMode == .click || orbPinned else {
            stopOutsideClickMonitors()
            return
        }
        guard localClickMonitor == nil else { return }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if !event.modifierFlags.contains(.control) { self?.handleOutsideClick(at: NSEvent.mouseLocation) }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if !event.modifierFlags.contains(.control) {
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                self?.handleOutsideClick(at: point)
            }
            return event
        }
    }

    private func stopOutsideClickMonitors() {
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        globalClickMonitor = nil
        localClickMonitor = nil
    }

    func handleOutsideClick(at point: NSPoint) {
        guard trackedMenus.isEmpty, let card = cardPanel, card.isVisible, let orb = orbPanel,
              !orb.frame.contains(point), !card.frame.contains(point) else { return }
        hoverBlockedUntilExit = orb.frame.contains(mouseLocation())
        collapse()
    }

    private func updateOpacity(for panel: DesktopWidgetPanel, pointer: NSPoint, animated: Bool = true) {
        let isOrb = panel === orbPanel
        let restore = restoreOpacityOnHover && (panel.frame.contains(pointer) || !trackedMenus.isEmpty)
        let opaque = (mode == .floatingOrb && !isOrb) || draggingPanel === panel || restore
        let restingOpacity = isOrb ? min(cardOpacity, Self.defaultOpacity) : cardOpacity
        setOpacity(of: panel, to: opaque ? 1 : restingOpacity, animated: animated)
    }

    private func setOpacity(of panel: DesktopWidgetPanel, to opacity: Double, animated: Bool) {
        let id = ObjectIdentifier(panel)
        guard !animated || opacityTargets[id] != opacity else { return }
        opacityTargets[id] = opacity
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.16 : 0
            panel.animator().alphaValue = CGFloat(opacity)
        }
    }

    private func stopHoverTimer() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        pendingTransition = nil
    }

    private func reconcileHover() {
        let pointer = mouseLocation()
        if let card = cardPanel, card.isVisible { updateOpacity(for: card, pointer: pointer) }
        if let orb = orbPanel, orb.isVisible { updateOpacity(for: orb, pointer: pointer) }
        guard mode == .floatingOrb, !isHidden, let orb = orbPanel, orb.isVisible else {
            stopHoverTimer()
            return
        }
        let overOrb = orb.frame.contains(pointer)
        if !orbPressed && !overOrb { hoverBlockedUntilExit = false }
        let cardVisible = cardPanel?.isVisible == true
        let overCard = cardVisible && cardPanel?.frame.contains(pointer) == true
        let target: HoverTransition?
        if orbTriggerMode == .click || orbPinned || orbPressed || !trackedMenus.isEmpty { target = nil }
        else if !cardVisible && overOrb && !hoverBlockedUntilExit { target = .expand }
        else if cardVisible && !overOrb && !overCard { target = .collapse }
        else { target = nil }

        guard target != pendingTransition else { return }
        stopHoverTimer()
        guard let target else { return }
        pendingTransition = target
        let timer = Timer(timeInterval: target.delay, repeats: false) { [weak self] _ in
            self?.applyHoverTransition(target)
        }
        hoverTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func applyHoverTransition(_ transition: HoverTransition) {
        // Read the pointer again in case ordering or moving a window lost an exit event.
        reconcileHover()
        guard pendingTransition == transition else { return }
        stopHoverTimer()
        if transition == .expand { expand() }
        else { collapse() }
        reconcileHover()
    }
}
