//
//  TerminalTab.swift
//  iGhostVT
//

import Combine
import Foundation
import GhosttyTerminal
import SwiftUI
import UIKit

/// Owns one terminal surface (`TerminalViewState`) and its daemon-backed session store.
@MainActor
final class TerminalTab: ObservableObject, Identifiable {
    let id = UUID()
    let terminal: TerminalViewState
    let customConfiguration: String
    let store: TerminalSessionStore
    let search: TerminalSearch
    let fontSize: TabFontSize
    private(set) var tmuxHost: TerminalTab?
    @Published private(set) var tmuxWindowID: UInt64?
    private var tmuxWindowTitle: String?

    /// The native tabs of a control session share one underlying transport.
    var backingTab: TerminalTab { tmuxHost ?? self }

    var actionTerminal: TerminalViewState? {
        #if canImport(TmuxControl)
            if store.tmux.isPresented {
                guard tmuxWindowID == store.tmux.selectedWindowID else { return nil }
                return store.tmux.focusedTerminal
            }
        #endif
        return terminal
    }

    func presentFind() {
        guard let terminal = actionTerminal else { return }
        search.useTerminal(terminal)
        search.present()
    }

    func setTmuxWindow(id: UInt64?, title: String? = nil) {
        guard tmuxWindowID != id || tmuxWindowTitle != title else { return }
        tmuxWindowTitle = title
        tmuxWindowID = id
    }

    init(tmuxHost host: TerminalTab, windowID: UInt64, title: String) {
        tmuxHost = host
        tmuxWindowTitle = title
        tmuxWindowID = windowID
        terminal = host.terminal
        store = host.store
        attributes = host.attributes
        search = host.search
        fontSize = host.fontSize
        remoteHostID = host.remoteHostID
        customConfiguration = host.customConfiguration
        daemonSession = DaemonSessionBox(id: nil, closesIfGone: false)
    }

    /// What the user has set on this tab — its lock and its font offset. Observed on
    /// its own (`TabAttributes`), so the views that show or change it are
    /// not re-evaluated on every retitle the way views of the tab are.
    let attributes: TabAttributes
    let lockedTouches = PassthroughSubject<Void, Never>()

    /// tmux window locks are local to this control connection. The backing
    /// shell keeps its own lock in its session attributes.
    var lockAttributes: TabAttributes {
        #if canImport(TmuxControl)
            if let tmuxWindowID, store.tmux.isPresented {
                return store.tmux.lockAttributes(for: tmuxWindowID)
            }
        #endif
        return attributes
    }

    var lock: TabLock? {
        get { lockAttributes.lock }
        set { lockAttributes.lock = newValue }
    }

    var isLocked: Bool {
        get { lockAttributes.isLocked }
        set { lockAttributes.isLocked = newValue }
    }

    var isKeyboardLocked: Bool {
        get { lockAttributes.isKeyboardLocked }
        set { lockAttributes.isKeyboardLocked = newValue }
    }

    var onSessionExit: (() -> Void)?

    private let daemonSession: DaemonSessionBox
    private var statusObservation: AnyCancellable?
    private var activityObservation: AnyCancellable?
    private var titleObservation: AnyCancellable?
    private var resizeThrottleObservation: AnyCancellable?
    private var scrollBehaviorObservation: AnyCancellable?
    private var lockObservation: AnyCancellable?

    private var sessionLock: TabLock?
    private var isLockUnsent = false
    private var sessionTitle: String?
    private var sessionFontOffset = 0
    private var isFontOffsetUnsent = false
    /// Preserves unknown attribute keys written by other clients when updating the whole dictionary.
    private var sessionOtherAttributes: [String: String] = [:]
    private var fontOffsetObservation: AnyCancellable?
    private var titleSyncObservation: AnyCancellable?

    let remoteHostID: String?

    var isRemote: Bool {
        remoteHostID != nil
    }

    /// Local daemon session ID (`nil` for remote tabs so local-only flows never mistake them).
    var daemonSessionID: UInt64? {
        isRemote ? nil : daemonSession.id
    }

    var remoteSessionID: UInt64? {
        isRemote ? daemonSession.id : nil
    }

    var currentDirectory: TerminalDirectory? {
        store.currentDirectory
    }

    var displayDirectory: String {
        currentDirectory?.label ?? TerminalDirectory.abbreviate(terminal.workingDirectory)
    }

    init(
        resumeDaemonSessionID: UInt64? = nil,
        closesIfSessionIsGone: Bool = false,
        inheritDirectoryFrom: UInt64? = nil,
        startDirectory: String? = nil,
        remoteHostID: String? = nil,
    ) {
        let daemonSession = DaemonSessionBox(id: resumeDaemonSessionID, closesIfGone: closesIfSessionIsGone)
        self.daemonSession = daemonSession
        let outputPosition = SessionOutputPosition()
        self.remoteHostID = remoteHostID
        let endpoint: DaemonEndpoint = remoteHostID.map { .remote(hostID: $0) } ?? .local
        let customConfiguration = GhosttyAppConfiguration.customConfiguration
        self.customConfiguration = customConfiguration
        let state = TerminalViewState(
            theme: GhosttyAppConfiguration.theme(custom: customConfiguration),
            terminalConfiguration: GhosttyAppConfiguration.terminal,
        )
        terminal = state
        let tabAttributes = TabAttributes()
        attributes = tabAttributes
        fontSize = TabFontSize(terminal: state, attributes: tabAttributes)
        search = TerminalSearch(terminal: state)
        state.onOpenURL = { link, _ in Self.openLink(link) }
        let exitRelay = ProcessExitRelay()
        store = TerminalSessionStore(makeTransport: {
            let transport = XPCDaemonTransport(
                endpoint: endpoint,
                shellPath: UserDefaults.standard.string(forKey: "Shell.path"),
                resumeSessionID: daemonSession.id,
                reopensLostSession: !daemonSession.closesIfGone,
                inheritDirectoryFrom: inheritDirectoryFrom,
                startDirectory: startDirectory,
                outputPosition: outputPosition,
            )
            transport.onSessionExit = { id, status in
                AppLog.info(.tabs, "session \(id) ended on its own, status \(status); its tab closes")
                daemonSession.clear(ifMatches: id)
                exitRelay.fire(status)
                if !endpoint.isRemote {
                    Task { @MainActor in
                        DaemonSessionDirectory.shared.refresh()
                    }
                }
            }
            return transport
        })
        store.recentDirectoryHostID = remoteHostID
        store.reconnectsPatiently = remoteHostID != nil
        if remoteHostID == nil {
            store.onHeldElsewhere = {
                HostSessionWatcher.shared.reconcile()
            }
        }
        exitRelay.handler = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                store.noteProcessExit(status: status)
                onSessionExit?()
            }
        }
        terminal.configuration = TerminalSurfaceOptions(
            backend: .inMemory(store.session),
            fontSize: fontSize.initialSize,
            resizeThrottleMilliseconds: Self.resizeThrottle(isShellInForeground: false),
            scrollBehavior: SmoothScrolling.behavior,
        )
        // Throttle and scrollBehavior sit outside surface identity: write both to `terminal.configuration`
        // (for future mounts) and to `attachedPlatformView?.configuration` (for the live surface).
        resizeThrottleObservation = Publishers.CombineLatest(
            store.$status.removeDuplicates(),
            store.$isShellInForeground.removeDuplicates(),
        )
        .map { status, isShell in
            Self.resizeThrottle(
                isShellInForeground: TerminalSessionStore.isIdleAtPrompt(
                    status: status,
                    isShellInForeground: isShell,
                ),
            )
        }
        .removeDuplicates()
        .sink { [weak self] milliseconds in
            guard let self else { return }
            terminal.configuration.resizeThrottleMilliseconds = milliseconds
            terminal.attachedPlatformView?.configuration.resizeThrottleMilliseconds = milliseconds
        }
        scrollBehaviorObservation = UserDefaults.observeChanges({ SmoothScrolling.behavior }) { [weak self] behavior in
            self?.applyScrollBehavior(behavior)
        }
        KeyboardBarStore.shared.apply(to: terminal)
        attributes.sessionID = resumeDaemonSessionID
        AppLog.info(
            .tabs,
            "tab \(id) created, resume id \(resumeDaemonSessionID.map(String.init) ?? "none"); waiting for the surface's first viewport",
        )
        let titleAndDirectory = Publishers.Merge5(
            terminal.$title.removeDuplicates().map { _ in () },
            store.$inferredTitle.removeDuplicates().map { _ in () },
            store.$processName.removeDuplicates().map { _ in () },
            terminal.$workingDirectory.removeDuplicates().map { _ in () },
            store.$currentDirectory.removeDuplicates().map { _ in () },
        )
        // Throttle OSC 2 title floods so SwiftUI tab views don't re-layout thousands of times a second.
        titleObservation = titleAndDirectory
            .throttle(for: Self.retitleInterval, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in
                self?.publishRetitle()
            }
        titleSyncObservation = Publishers.Merge(
            terminal.$title.removeDuplicates().map { _ in () },
            store.$inferredTitle.removeDuplicates().map { _ in () },
        )
        .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
        .sink { [weak self] in
            self?.storeTitleInSession()
        }
        statusObservation = store.$status.sink { [weak self] status in
            guard status == .connected else { return }
            Task { @MainActor [weak self] in
                self?.recordDaemonSessionID()
            }
        }
        activityObservation = titleAndDirectory
            .merge(with: store.$status.removeDuplicates().map { _ in () })
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { _ in
                Task { @MainActor in
                    SessionActivityController.shared.refresh()
                }
            }
        lockObservation = attributes.$lock.removeDuplicates().sink { [weak self] lock in
            guard let self else { return }
            (terminal.attachedPlatformView as? LockableTerminalView)?.applyTabLock(lock)
            storeLockInSession(lock)
        }
        #if canImport(TmuxControl)
            store.tmux.onLockedTouch = { [weak self] in self?.lockedTouches.send() }
        #endif
        // The lock lives in the daemon's session as well, so a relaunch —
        // or a crash, which runs no termination code — finds it again: an
        // attach states what the session kept, and the tab adopts it.
        // A pinch moves the offset a point at a time; the session hears the
        // newest at most twice a second.
        fontOffsetObservation = attributes.$fontOffset
            .removeDuplicates()
            .throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] offset in
                self?.storeFontOffsetInSession(offset)
            }
        store.onSessionAttributes = { [weak self] attributes, isResumed in
            self?.adoptSessionAttributes(attributes, isResumed: isResumed)
        }
        search.isAvailable = { [weak self] in
            self?.isCoveredByStatusAlert == false
        }
        terminal.makePlatformView = { [weak self] in
            let view = LockableTerminalView(frame: .zero)
            view.awaitConnection = { [weak self] in
                await self?.store.waitUntilConnected() ?? false
            }
            view.terminalColumns = { [weak self] in
                self?.store.viewportColumns
            }
            view.applyTabLock(self?.attributes.lock)
            view.permitsTerminalFocus = { [weak self] in
                guard let self, terminal.isSurfaceVisible else { return false }
                #if canImport(TmuxControl)
                    return !store.tmux.isPresented
                #else
                    return true
                #endif
            }
            view.onLockedTouch = { [weak self] in
                self?.lockedTouches.send()
            }
            view.onFind = { [weak self] needle in
                self?.search.present(needle: needle)
            }
            view.onDroppedPaths = { [weak self] paths in
                guard let self else { return }
                attributes.noteDropped(paths: paths, isRemote: remoteHostID != nil)
            }
            if let hostID = self?.remoteHostID {
                view.uploadDroppedFiles = { [weak self] files in
                    guard let self else { return files.map { _ in nil } }
                    return await store.uploadDroppedFiles(files, to: .remote(hostID: hostID))
                }
            }
            return view
        }
    }

    /// Only allow http(s) links so untrusted terminal output (including OSC 8) cannot invoke arbitrary URL schemes.
    static func openLink(_ link: String) -> Bool {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
        else { return false }
        UIApplication.shared.open(url)
        return true
    }

    private func storeLockInSession(_ lock: TabLock?) {
        guard lock != sessionLock || isLockUnsent else { return }
        let fontOffset = isFontOffsetUnsent ? attributes.fontOffset : sessionFontOffset
        if !storeAttributesInSession(lock: lock, fontOffset: fontOffset) {
            isLockUnsent = true
        }
    }

    private func storeFontOffsetInSession(_ fontOffset: Int) {
        guard fontOffset != sessionFontOffset || isFontOffsetUnsent else { return }
        let lock = isLockUnsent ? attributes.lock : sessionLock
        if !storeAttributesInSession(lock: lock, fontOffset: fontOffset) {
            isFontOffsetUnsent = true
        }
    }

    private func storeTitleInSession() {
        guard titleForSession != sessionTitle, !isLockUnsent, !isFontOffsetUnsent else { return }
        storeAttributesInSession(lock: sessionLock, fontOffset: sessionFontOffset)
    }

    @discardableResult
    private func storeAttributesInSession(lock: TabLock?, fontOffset: Int) -> Bool {
        let title = titleForSession
        var attributes = sessionOtherAttributes
        attributes[iGhostVTSessionAttribute.lock] = lock?.sessionAttribute
        attributes[iGhostVTSessionAttribute.title] = title
        attributes[iGhostVTSessionAttribute.fontOffset] = fontOffset == 0 ? nil : String(fontOffset)
        guard store.setSessionAttributes(attributes) else { return false }
        sessionLock = lock
        sessionTitle = title
        sessionFontOffset = fontOffset
        isLockUnsent = false
        isFontOffsetUnsent = false
        return true
    }

    private var titleForSession: String? {
        let title = reportedTitle
        return title.isEmpty ? nil : String(title.prefix(256))
    }

    private func adoptSessionAttributes(_ attributes: [String: String], isResumed: Bool) {
        let held = TabLock(sessionAttribute: attributes[iGhostVTSessionAttribute.lock])
        let heldFontOffset = attributes[iGhostVTSessionAttribute.fontOffset].flatMap(Int.init) ?? 0
        sessionLock = held
        sessionTitle = attributes[iGhostVTSessionAttribute.title]
        sessionFontOffset = heldFontOffset
        sessionOtherAttributes = attributes.filter { !Self.ownedAttributeKeys.contains($0.key) }
        defer { storeTitleInSession() }
        if isResumed, !isLockUnsent {
            if self.attributes.lock != held {
                AppLog.info(
                    .tabs,
                    "tab \(id) takes the lock its session kept: \(held?.sessionAttribute ?? "none")",
                )
                self.attributes.lock = held
            }
        } else {
            storeLockInSession(self.attributes.lock)
        }
        if isResumed, !isFontOffsetUnsent {
            if self.attributes.fontOffset != heldFontOffset {
                AppLog.info(.tabs, "tab \(id) takes the font offset its session kept: \(heldFontOffset)")
            }
            fontSize.setOffset(heldFontOffset)
        } else {
            storeFontOffsetInSession(self.attributes.fontOffset)
        }
    }

    private static let ownedAttributeKeys: Set<String> = [
        iGhostVTSessionAttribute.lock,
        iGhostVTSessionAttribute.title,
        iGhostVTSessionAttribute.fontOffset,
    ]

    private static let retitleInterval: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(250)

    private(set) var animatesRetitle = true
    private var lastRetitle = Date.distantPast

    private func publishRetitle() {
        let now = Date()
        animatesRetitle = now.timeIntervalSince(lastRetitle) >= 1
        lastRetitle = now
        guard animatesRetitle else {
            objectWillChange.send()
            return
        }
        withAnimation(DS.Motion.smooth) {
            objectWillChange.send()
        }
    }

    var displayTitle: String {
        if let tmuxWindowID { return tmuxWindowTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "@\(tmuxWindowID)" }
        if !reportedTitle.isEmpty {
            return reportedTitle
        }
        return store.processName.isEmpty ? store.endpointDescription : store.processName
    }

    var secondaryTitle: String {
        let name = directoryName
        if let remoteHostName {
            return name.isEmpty ? remoteHostName : "\(name) · \(remoteHostName)"
        }
        return name
    }

    var directoryName: String {
        let directory = displayDirectory
        return directory.isEmpty ? "" : TerminalDirectory(path: directory).name
    }

    var remoteHostName: String? {
        remoteHostID.flatMap { PairedRemoteHostStore.host(id: $0)?.displayName }
    }

    var reportedTitle: String {
        let raw = terminal.title.isEmpty ? store.inferredTitle : terminal.title
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasLiveSession: Bool {
        daemonSession.id != nil || store.status == .connected
    }

    private func applyScrollBehavior(_ behavior: TerminalScrollBehavior) {
        guard terminal.configuration.scrollBehavior != behavior else { return }
        terminal.configuration.scrollBehavior = behavior
        terminal.attachedPlatformView?.configuration.scrollBehavior = behavior
    }

    private static func resizeThrottle(isShellInForeground: Bool) -> Double {
        isShellInForeground ? 0 : 128
    }

    var hasRunningProgram: Bool {
        guard hasLiveSession else { return false }
        return !store.isIdleAtPrompt
    }

    var isCoveredByStatusAlert: Bool {
        if !MacLaunchAgent.shared.isReady {
            return true
        }
        if case .failed = store.status {
            return true
        }
        return store.isHeldElsewhere
    }

    /// The visible surface's image when the overview opened. Other cards
    /// use viewport text so switching tabs needs no UIKit snapshot.
    @Published private(set) var previewImage: UIImage?
    @Published private(set) var tmuxPreviewText = ""
    private var previewRead: Task<Void, Never>?

    func leavePreview() {
        if previewImage != nil { previewImage = nil }
        #if canImport(TmuxControl)
            guard let tmuxWindowID, store.tmux.selectedWindowID == tmuxWindowID,
                  let pane = store.tmux.focusedSession, let view = pane.terminal.attachedPlatformView
            else { return }
            let session = pane.session
            previewRead?.cancel()
            previewRead = Task { [weak self] in
                // Keep the outgoing pane's surface alive through the read.
                defer { withExtendedLifetime(view) {} }
                let text = await Task.detached(priority: .utility) { session.readViewportText() }.value
                guard !Task.isCancelled, let self, let text else { return }
                tmuxPreviewText = text
            }
        #endif
    }

    /// Records the surface's current frame as the preview. Only a
    /// rendering surface has one to give: a paused one
    /// (`isSurfaceVisible == false`) may never have presented a frame, and
    /// `snapshotImage()` of that is an empty image, not `nil` — so the
    /// capture happens when the switcher opens on the visible tab.
    func capturePreview() {
        var source = terminal
        #if canImport(TmuxControl)
            if tmuxWindowID != nil {
                guard let pane = actionTerminal else { return }
                source = pane
            }
        #endif
        guard source.isSurfaceVisible,
              let image = source.attachedPlatformView?.snapshotImage()
        else { return }
        previewImage = image
    }

    func pasteDroppedFile(_ file: DroppedFile) async {
        var view = terminal.attachedPlatformView as? LockableTerminalView
        for _ in 0 ..< 20 where view == nil {
            try? await Task.sleep(nanoseconds: 50_000_000)
            view = terminal.attachedPlatformView as? LockableTerminalView
        }
        guard let view else {
            AppLog.warning(.drop, "dropped file not pasted: the tab has no surface")
            return
        }
        guard await store.waitUntilConnected() else {
            AppLog.warning(.drop, "dropped file not pasted: the tab never connected")
            return
        }
        view.paste(text: TerminalDropDelegate.shellEscaped(file.path) + " ")
        attributes.noteDropped(paths: [file.path], isRemote: file.isRemote)
    }

    func snapshotPreview() -> String {
        #if canImport(TmuxControl)
            if let tmuxWindowID {
                guard store.tmux.selectedWindowID == tmuxWindowID else { return tmuxPreviewText }
                return store.tmux.focusedSession?.session.readViewportText() ?? tmuxPreviewText
            }
        #endif
        return store.session.readViewportText() ?? ""
    }

    func close() {
        guard tmuxHost == nil else { return }
        let transport = store.activeTransport as? XPCDaemonTransport
        let endpoint: DaemonEndpoint = remoteHostID.map { .remote(hostID: $0) } ?? .local
        if let transport {
            transport.closeSession()
        } else if let id = daemonSession.id {
            XPCDaemonTransport.killSession(id, at: endpoint)
        }
        if remoteHostID != nil {
            store.disconnect()
            return
        }
        if let id = transport?.currentSessionID ?? daemonSession.id {
            DaemonSessionDirectory.shared.evict(id)
        }
        store.disconnect()
        DaemonSessionDirectory.shared.refresh()
    }

    func detach() {
        guard tmuxHost == nil else { return }
        store.disconnect()
    }

    private func recordDaemonSessionID() {
        guard
            let transport = store.activeTransport as? XPCDaemonTransport,
            let id = transport.currentSessionID
        else { return }
        daemonSession.id = id
        daemonSession.closesIfGone = false
        // Only local tabs populate `attributes.sessionID` (drives Move to New Window).
        if remoteHostID != nil {
            return
        }
        attributes.sessionID = id
        DaemonSessionDirectory.shared.refresh()
    }
}

private final class ProcessExitRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (@Sendable (Int32) -> Void)?

    var handler: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _handler
        }
        set {
            lock.lock()
            _handler = newValue
            lock.unlock()
        }
    }

    func fire(_ status: Int32) {
        handler?(status)
    }
}

private final class DaemonSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _id: UInt64?
    private var _closesIfGone: Bool

    init(id: UInt64?, closesIfGone: Bool = false) {
        _id = id
        _closesIfGone = closesIfGone
    }

    var closesIfGone: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _closesIfGone
        }
        set {
            lock.lock()
            _closesIfGone = newValue
            lock.unlock()
        }
    }

    var id: UInt64? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _id
        }
        set {
            lock.lock()
            _id = newValue
            lock.unlock()
        }
    }

    func clear(ifMatches id: UInt64) {
        lock.lock()
        if _id == id {
            _id = nil
        }
        lock.unlock()
    }
}
