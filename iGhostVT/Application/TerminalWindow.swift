//
//  TerminalWindow.swift
//  iGhostVT
//

import Combine
import UIKit

/// Per-window UI presentations and sidebar state shared between menu commands and SwiftUI.
@MainActor
final class WindowInterfaceState: ObservableObject {
    @Published private(set) var showsSwitcher = false
    @Published var showsSettingsSheet = false
    @Published var sidebar = SidebarState()

    var showsSidebar: Bool {
        get { sidebar.showsSidebar }
        set {
            guard sidebar.showsSidebar != newValue else { return }
            sidebar.showsSidebar = newValue
        }
    }

    var sidebarWidth: Double {
        get { sidebar.sidebarWidth }
        set {
            let clamped = SidebarState.clampWidth(newValue)
            guard sidebar.sidebarWidth != clamped else { return }
            sidebar.sidebarWidth = clamped
        }
    }

    var collapsedDevices: Set<String> {
        sidebar.collapsedDevices
    }

    func isDeviceCollapsed(_ key: String) -> Bool {
        sidebar.isDeviceCollapsed(key)
    }

    func toggleDeviceCollapsed(_ key: String) {
        sidebar.toggleDeviceCollapsed(key)
    }

    func expandDevice(_ key: String) {
        guard sidebar.isDeviceCollapsed(key) else { return }
        sidebar.expandDevice(key)
    }

    let didBecomeKey = PassthroughSubject<Void, Never>()
    /// Cleared in `SceneDelegate.sceneDidDisconnect` to break the `RootView` retain cycle.
    var focusActiveTerminal: (() -> UIResponder?)?
    var willShowSwitcher: (() -> Void)?
    var didHideSwitcher: (() -> Void)?

    weak var window: UIWindow?
    weak var tabManager: TabManager?

    @MainActor
    func showRemoteAccess() {
        SettingsSheet.remoteAccessRequest.send(true)
        showsSettingsSheet = true
    }

    // MARK: - The tab overview

    private var switcherPanel: TabSwitcherPanel?
    private var switcherAttempt: DispatchWorkItem?
    private static let switcherPresentLimit: TimeInterval = 2

    var isSwitcherShowing: Bool {
        showsSwitcher || switcherPanel != nil
    }

    /// Presents directly via UIKit rather than SwiftUI's `fullScreenCover` so rejected
    /// presentations (e.g. while a menu dismisses) can retry without leaving stale binding state.
    func openSwitcher() {
        guard switcherPanel == nil else { return }
        guard let window, let host = window.rootViewController, let tabManager else { return }
        let panel = TabSwitcherPanel(tabManager: tabManager) { [weak self] in
            self?.closeSwitcher()
        }
        panel.onAppear = { [weak self] in
            self?.showsSwitcher = true
        }
        panel.onDisappear = { [weak self] in
            self?.switcherDidDisappear()
        }
        switcherPanel = panel
        willShowSwitcher?()
        presentSwitcher(panel, on: host, until: CFAbsoluteTimeGetCurrent() + Self.switcherPresentLimit)
    }

    func toggleSwitcher() {
        if switcherPanel != nil {
            closeSwitcher()
        } else {
            openSwitcher()
        }
    }

    func closeSwitcher() {
        switcherAttempt?.cancel()
        switcherAttempt = nil
        guard let panel = switcherPanel else { return }
        guard panel.presentingViewController != nil else {
            switcherPanel = nil
            return
        }
        guard !panel.isBeingDismissed else { return }
        panel.dismiss(animated: true)
    }

    private func switcherDidDisappear() {
        switcherAttempt?.cancel()
        switcherAttempt = nil
        switcherPanel = nil
        showsSwitcher = false
        didHideSwitcher?()
    }

    private func presentSwitcher(
        _ panel: TabSwitcherPanel,
        on host: UIViewController,
        until deadline: CFAbsoluteTime,
    ) {
        guard switcherPanel === panel, panel.presentingViewController == nil else { return }
        guard CFAbsoluteTimeGetCurrent() < deadline else {
            AppLog.warning(.tabs, "the tab overview was not presented: the window stayed busy")
            switcherPanel = nil
            return
        }
        if host.presentedViewController == nil {
            host.present(panel, animated: true)
        }
        guard panel.presentingViewController == nil else { return }
        let attempt = DispatchWorkItem { [weak self, weak panel] in
            guard let self, let panel else { return }
            presentSwitcher(panel, on: host, until: deadline)
        }
        switcherAttempt?.cancel()
        switcherAttempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: attempt)
    }
}

/// Top-level window responder routing menu commands and unconsumed hardware typing to the active tab.
final class TerminalWindow: UIWindow, AppCommandResponder {
    let tabManager: TabManager
    let interface: WindowInterfaceState

    init(windowScene: UIWindowScene, tabManager: TabManager, interface: WindowInterfaceState) {
        self.tabManager = tabManager
        self.interface = interface
        super.init(windowScene: windowScene)
        interface.window = self
        interface.tabManager = tabManager
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    #if targetEnvironment(macCatalyst)
        override func becomeKey() {
            super.becomeKey()
            interface.didBecomeKey.send()
        }
    #else
        private var lastHardwareKeyAt: TimeInterval?
        private var lastTypingActivityAt: TimeInterval?
        private var typingPresses: Set<ObjectIdentifier> = []
        private var suppressedPointerTouches: Set<ObjectIdentifier> = []

        override func resignKey() {
            typingPresses.removeAll()
            suppressedPointerTouches.removeAll()
            lastHardwareKeyAt = nil
            lastTypingActivityAt = nil
            super.resignKey()
        }

        override func sendEvent(_ event: UIEvent) {
            if let presses = event as? UIPressesEvent {
                trackTyping(presses)
            } else {
                recordPointerPressDuringTyping(event)
                recordTabBarTouches(event)
            }
            if !shouldSuppressPointer(event) { super.sendEvent(event) }
        }

        private func recordTabBarTouches(_ event: UIEvent) {
            guard AppLog.writesVerbose, event.type == .touches, let touches = event.allTouches else { return }
            let top = max(safeAreaInsets.top, rootViewController?.viewIfLoaded?.safeAreaInsets.top ?? 0)
            for touch in touches where touch.type == .direct {
                let phase = touch.phase
                guard phase == .began || phase == .ended || phase == .cancelled,
                      touch.location(in: self).y <= top + TabStripBar.height
                else { continue }
                let target = touch.view.map { String(describing: type(of: $0)) } ?? "none"
                AppLog.verbose(.tabs, "finger phase=\(phase.rawValue) at top bar, target=\(target)")
            }
        }

        private func trackTyping(_ event: UIPressesEvent) {
            for press in event.allPresses {
                let id = ObjectIdentifier(press)
                switch press.phase {
                case .began where Self.isTypingPress(press):
                    typingPresses.insert(id)
                    lastHardwareKeyAt = event.timestamp
                    lastTypingActivityAt = event.timestamp
                case .ended, .cancelled:
                    if typingPresses.remove(id) != nil { lastTypingActivityAt = event.timestamp }
                default:
                    break
                }
            }
        }

        private func shouldSuppressPointer(_ event: UIEvent) -> Bool {
            guard event.type == .scroll || event.type == .touches else { return false }
            let isTyping = !typingPresses.isEmpty || lastTypingActivityAt.map {
                (0..<TypingPointerSuppression.gracePeriod).contains(event.timestamp - $0)
            } == true
            let shouldBlock = isTyping && TypingPointerSuppression.isEnabled
            if event.type == .scroll { return shouldBlock }
            guard let touches = event.allTouches, !touches.isEmpty else { return false }
            defer {
                for touch in touches where touch.phase == .ended || touch.phase == .cancelled {
                    suppressedPointerTouches.remove(ObjectIdentifier(touch))
                }
            }
            guard touches.allSatisfy({ $0.type == .indirectPointer }) else { return false }

            // Drop whole suppressed sequences, even if the timer expires
            // before release. Let pointer interactions already in flight finish.
            let suppress = touches.allSatisfy { touch in
                suppressedPointerTouches.contains(ObjectIdentifier(touch))
                    || (shouldBlock && touch.phase == .began)
            }
            if suppress {
                for touch in touches where touch.phase == .began {
                    suppressedPointerTouches.insert(ObjectIdentifier(touch))
                }
            }
            return suppress
        }

        /// Record only UIKit input metadata. This distinguishes an incoming
        /// press from a keyboard-triggered action inside the terminal.
        private func recordPointerPressDuringTyping(_ event: UIEvent) {
            guard event.type == .touches, let lastHardwareKeyAt,
                  (0..<0.35).contains(event.timestamp - lastHardwareKeyAt),
                  let touch = event.allTouches?.first(where: {
                      $0.phase == .began && ($0.type == .indirectPointer || $0.type == .direct)
                  })
            else { return }
            let elapsed = Int((event.timestamp - lastHardwareKeyAt) * 1_000)
            let input = touch.type == .indirectPointer ? "pointer" : "touch"
            AppLog.info(.keyboard, "UIKit \(input) press \(elapsed) ms after hardware key, buttons=\(event.buttonMask.rawValue)")
        }
    #endif

    static func requestNewWindow() {
        guard UIApplication.shared.supportsMultipleScenes else { return }
        UIApplication.shared.requestSceneSessionActivation(
            nil,
            userActivity: nil,
            options: nil,
            errorHandler: nil,
        )
    }

    // MARK: - Typing Without Focus

    private var forwardedPresses: [UIPress: UIResponder] = [:]

    /// Captures unconsumed hardware typing when no focus-system item is focused so the first
    /// keystroke on an unfocused tab focuses and reaches the terminal instead of being dropped.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard presses.allSatisfy(Self.isTypingPress),
              !isShowingModal,
              UIFocusSystem.focusSystem(for: self)?.focusedItem == nil,
              let terminal = interface.focusActiveTerminal?()
        else {
            super.pressesBegan(presses, with: event)
            return
        }
        for press in presses {
            forwardedPresses[press] = terminal
        }
        terminal.pressesBegan(presses, with: event)
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, ending: false) { $0.pressesChanged($1, with: event) }
        if !rest.isEmpty { super.pressesChanged(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, ending: true) { $0.pressesEnded($1, with: event) }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = forward(presses, ending: true) { $0.pressesCancelled($1, with: event) }
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    private func forward(
        _ presses: Set<UIPress>,
        ending: Bool,
        deliver: (UIResponder, Set<UIPress>) -> Void,
    ) -> Set<UIPress> {
        var rest = presses
        for press in presses {
            let terminal = ending ? forwardedPresses.removeValue(forKey: press) : forwardedPresses[press]
            guard let terminal else { continue }
            rest.remove(press)
            deliver(terminal, [press])
        }
        return rest
    }

    private static func isTypingPress(_ press: UIPress) -> Bool {
        guard let key = press.key else { return false }
        if key.modifierFlags.contains(.command) || KeyShortcuts.shortcut(for: key) != nil { return false }
        switch key.keyCode {
        case .keyboardLeftShift, .keyboardRightShift, .keyboardLeftControl, .keyboardRightControl,
             .keyboardLeftAlt, .keyboardRightAlt, .keyboardLeftGUI, .keyboardRightGUI,
             .keyboardCapsLock, .keyboardLANG1, .keyboardLANG2:
            return false
        default:
            return true
        }
    }

    // MARK: - Validation

    private var isShowingModal: Bool {
        rootViewController?.presentedViewController != nil
    }

    private var activeTab: TerminalTab? {
        tabManager.activeTab
    }

    private var hasActiveTab: Bool {
        !isShowingModal && activeTab != nil
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(newTab(_:)), #selector(showSettings(_:)), #selector(closeTab(_:)):
            return !isShowingModal
        case #selector(splitTmuxPaneSideBySide(_:)), #selector(splitTmuxPaneTopAndBottom(_:)), #selector(closeTmuxPane(_:)):
            return hasActiveTab && activeTab?.tmuxWindowID != nil
        case #selector(selectPreviousTmuxPane(_:)), #selector(selectNextTmuxPane(_:)):
            #if canImport(TmuxControl) && !targetEnvironment(macCatalyst)
                guard let tab = paneNavigationTab else { return false }
                return tab.store.tmux.canCyclePanes
            #else
                return false
            #endif
        case #selector(toggleTabSwitcher(_:)):
            return !isShowingModal || interface.showsSwitcher
        case #selector(newWindow(_:)), #selector(closeWindow(_:)):
            return UIApplication.shared.supportsMultipleScenes
        case #selector(toggleTabSidebar(_:)):
            return !isShowingModal && traitCollection.horizontalSizeClass == .regular
        case #selector(selectTab(_:)):
            guard hasActiveTab, let index = Self.tabIndex(of: sender) else { return false }
            return tab(atCommandIndex: index) != nil
        case #selector(increaseFontSize(_:)):
            return hasActiveTab && activeTab?.fontSize.canStep(by: 1) == true
        case #selector(decreaseFontSize(_:)):
            return hasActiveTab && activeTab?.fontSize.canStep(by: -1) == true
        case #selector(resetFontSize(_:)):
            return hasActiveTab && activeTab?.attributes.fontOffset != 0
        case #selector(exportTabText(_:)),
             #selector(clearScreen(_:)),
             #selector(showNextTab(_:)),
             #selector(showPreviousTab(_:)),
             #selector(toggleTabLock(_:)):
            return hasActiveTab
        case #selector(findInTerminal(_:)),
             #selector(findNextMatch(_:)),
             #selector(findPreviousMatch(_:)),
             #selector(findSelection(_:)):
            return hasActiveTab && activeTab?.isCoveredByStatusAlert == false
        case #selector(toggleKeyboardLock(_:)):
            #if targetEnvironment(macCatalyst)
                return false
            #else
                return hasActiveTab
            #endif
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    override func validate(_ command: UICommand) {
        super.validate(command)
        switch command.action {
        case #selector(toggleTabSidebar(_:)):
            command.title = interface.showsSidebar
                ? NSLocalizedString("Hide Sidebar", comment: "Menu item: hides the tab sidebar")
                : NSLocalizedString("Show Sidebar", comment: "Menu item: shows the tab sidebar")
        case #selector(toggleTabSwitcher(_:)):
            command.title = interface.showsSwitcher
                ? NSLocalizedString("Exit Tab Overview", comment: "Menu item: closes the tab overview")
                : NSLocalizedString("Show All Tabs", comment: "Menu item: opens the tab overview")
        case #selector(closeTab(_:)):
            command.title = activeTab == nil
                ? NSLocalizedString("Close Window", comment: "Menu item: closes the window")
                : NSLocalizedString("Close Tab", comment: "Menu item: closes the active terminal tab")
        case #selector(toggleTabLock(_:)):
            command.state = activeTab?.isLocked == true ? .on : .off
        case #selector(toggleKeyboardLock(_:)):
            command.state = activeTab?.isKeyboardLocked == true ? .on : .off
        default:
            break
        }
    }

    private static func tabIndex(of sender: Any?) -> Int? {
        (sender as? UICommand)?.propertyList as? Int
    }

    private func tab(atCommandIndex index: Int) -> TerminalTab? {
        let tabs = tabManager.tabs
        if index == AppMenus.lastTabIndex {
            return tabs.last
        }
        return tabs.indices.contains(index) ? tabs[index] : nil
    }

    // MARK: - File

    func newTab(_ sender: Any?) {
        if tabManager.newTmuxTabIfActive() { return }
        if (sender as? UIKeyCommand)?.propertyList as? String == AppMenus.aliasPropertyList {
            _ = tabManager.newTab(.home)
        } else {
            _ = tabManager.newTab(besideActiveTab: true)
        }
    }

    func newWindow(_: Any?) {
        if tabManager.newTmuxTabIfActive() { return }
        Self.requestNewWindow()
    }

    func closeTab(_: Any?) {
        guard let tab = activeTab else { return closeEmptyWindow() }
        tabManager.requestClose(tab, from: .keyCommand)
    }

    func splitTmuxPaneSideBySide(_: Any?) { splitTmuxPane(sideBySide: true) }

    func splitTmuxPaneTopAndBottom(_: Any?) { splitTmuxPane(sideBySide: false) }

    private func splitTmuxPane(sideBySide: Bool) {
        #if canImport(TmuxControl)
            guard let tab = activeTab, let id = tab.tmuxWindowID else { return }
            tab.store.tmux.splitPane(in: id, sideBySide: sideBySide)
        #endif
    }

    func closeTmuxPane(_: Any?) {
        #if canImport(TmuxControl)
            guard let tab = activeTab, let id = tab.tmuxWindowID else { return }
            tab.store.tmux.closePane(in: id)
        #endif
    }

    /// The Mac quits through AppKit's `terminate:` when this was the last
    /// window, so `applicationWillTerminate` runs as it does for ⌘Q — the
    /// system's own window close would leave an app with no window and no
    /// way back but the Dock. iOS destroys the scene — the system's window
    /// close, which ends the app when no window is left — and a phone, which
    /// has only the one scene, is sent home.
    private func closeEmptyWindow() {
        #if targetEnvironment(macCatalyst)
            let hasOtherWindows = UIApplication.shared.connectedScenes.contains { scene in
                scene !== windowScene
                    && scene.activationState != .unattached
                    && !SettingsWindow.isSettings(scene.session)
            }
            if hasOtherWindows {
                closeWindow(nil)
            } else {
                AppTermination.terminate()
            }
        #else
            if UIApplication.shared.supportsMultipleScenes {
                closeWindow(nil)
            } else {
                _ = UIApplication.shared.perform(NSSelectorFromString("suspend"))
            }
        #endif
    }

    func closeWindow(_: Any?) {
        guard let session = windowScene?.session else { return }
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil, errorHandler: nil)
    }

    func exportTabText(_: Any?) {
        guard let tab = activeTab else { return }
        TabPageExport.exportText(of: tab, in: self)
    }

    func showSettings(_: Any?) {
        interface.showsSettingsSheet = true
    }

    // MARK: - View

    func toggleTabSidebar(_: Any?) {
        interface.showsSidebar.toggle()
    }

    func toggleTabSwitcher(_: Any?) {
        interface.toggleSwitcher()
    }

    func increaseFontSize(_: Any?) {
        activeTab?.fontSize.step(by: 1)
    }

    func decreaseFontSize(_: Any?) {
        activeTab?.fontSize.step(by: -1)
    }

    func resetFontSize(_: Any?) {
        activeTab?.fontSize.reset()
    }

    func clearScreen(_: Any?) {
        _ = activeTab?.terminal.performBindingAction("clear_screen")
    }

    // MARK: - Find

    func findInTerminal(_: Any?) {
        activeTab?.presentFind()
    }

    func findNextMatch(_: Any?) {
        activeTab?.search.navigate(.older)
    }

    func findPreviousMatch(_: Any?) {
        activeTab?.search.navigate(.newer)
    }

    func findSelection(_: Any?) {
        guard let tab = activeTab, let terminal = tab.actionTerminal else { return }
        tab.search.useTerminal(terminal)
        _ = terminal.performBindingAction("search_selection")
    }

    // MARK: - Window

    func showNextTab(_: Any?) {
        tabManager.activateAdjacentTab(offset: 1)
    }

    func showPreviousTab(_: Any?) {
        tabManager.activateAdjacentTab(offset: -1)
    }

    func selectPreviousTmuxPane(_: Any?) { cycleTmuxPane(offset: -1) }

    func selectNextTmuxPane(_: Any?) { cycleTmuxPane(offset: 1) }

    #if canImport(TmuxControl) && !targetEnvironment(macCatalyst)
        private var paneNavigationTab: TerminalTab? {
            guard hasActiveTab, let tab = activeTab, let id = tab.tmuxWindowID,
                  id == tab.store.tmux.selectedWindowID, !tab.isLocked,
                  !tab.search.isEditing, !tab.isCoveredByStatusAlert
            else { return nil }
            return tab
        }
    #endif

    private func cycleTmuxPane(offset: Int) {
        #if canImport(TmuxControl) && !targetEnvironment(macCatalyst)
            guard let tab = paneNavigationTab,
                  let terminal = tab.store.tmux.cyclePane(offset: offset)
            else { return }
            tab.search.dismissIfTargetChanged(to: terminal)
        #endif
    }

    func selectTab(_ sender: Any?) {
        guard let index = Self.tabIndex(of: sender), let tab = tab(atCommandIndex: index) else { return }
        tabManager.activeTabID = tab.id
    }

    func toggleTabLock(_: Any?) {
        activeTab?.isLocked.toggle()
    }

    func toggleKeyboardLock(_: Any?) {
        activeTab?.isKeyboardLocked.toggle()
    }
}
