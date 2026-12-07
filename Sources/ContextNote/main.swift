import AppKit
import CoreGraphics
import SwiftUI
import UserNotifications

private final class NotePanel: NSPanel {
    var handleLockedUndo: ((Bool) -> Bool)?
    override var canBecomeKey: Bool { true }

    // A fast second click in the custom drag strip can otherwise be treated like
    // a macOS title-bar double click and zoom the note to the whole visible screen.
    override func performZoom(_ sender: Any?) {}
    override func zoom(_ sender: Any?) {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.charactersIgnoringModifiers?.lowercased() == "z",
           modifiers.contains(.command),
           handleLockedUndo?(modifiers.contains(.shift)) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown && level == .normal {
            orderFrontRegardless()
        }
        super.sendEvent(event)
    }
}

private final class AppDockHandlePanel: NSPanel {
    var onClick: (() -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onClick?()
            return
        }
        super.sendEvent(event)
    }
}

private struct AppDockHandleView: View {
    let expansionDirection: EdgeDockSide

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.black.opacity(0.58))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.32))
                }
            Image(systemName: expansionDirection == .left ? "chevron.left" : "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.94))
        }
        .padding(2)
        .accessibilityLabel("展开便签")
    }
}

private struct AppWindowAnchor {
    let frame: NSRect
    let screen: NSScreen
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let store = NoteStore()
    private var window: NSWindow!
    private var hoverTimer: Timer?
    private var statusItem: NSStatusItem?
    private var noteVisibilityMenuItem: NSMenuItem?
    private var visibilityTask: Task<Void, Never>?
    private var dailyReminderTimer: Timer?
    private var dailyReminderActivity: NSObjectProtocol?
    private var dailyReminderDeferred = false
    private var fallbackReminderTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var globalMouseMonitor: Any?
    private var dockTrackingTimer: Timer?
    private var dockHandleWindow: AppDockHandlePanel?
    private var windowPolicy: NoteWindowPolicy?
    private var hiddenByUser = false
    private var edgeDockEligible = false
    private var edgeDockExpanded = false
    private var edgeDockApp: NSRunningApplication?
    private var contextApp: NSRunningApplication?
    private let contextClock = ContinuousClock()
    private var nextFullscreenCheck: ContinuousClock.Instant?
    private var dockHandleDirection: EdgeDockSide?
    private var expandedEdgeDockFrame: NSRect?
    private var changingEdgeDockFrame = false
    private let dockHandleSize = NSSize(width: 34, height: 74)
    private let dockGap: CGFloat = 6

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        updateStatusItemVisibility()
        let startFrame = store.restoredFrame() ?? NSRect(x: 120, y: 320, width: 360, height: 440)
        let panel = NotePanel(
            contentRect: startFrame,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.handleLockedUndo = { [weak self] isRedo in
            guard let self, store.isTextLocked else { return false }
            if !isRedo { _ = store.performTransientTaskUndo?() }
            return true
        }
        panel.title = "情境便签"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 240, height: 200)
        panel.isMovableByWindowBackground = false
        window = panel
        dockHandleWindow = makeDockHandleWindow()
        store.panelWindow = panel
        store.updateBackgroundDecodeLimit(for: panel)
        panel.contentView = NSHostingView(rootView: NoteView(store: store))
        panel.delegate = self
        store.save(frame: startFrame)
        store.windowBehaviorChanged = { [weak self] in self?.refreshFullscreenVisibility() }
        store.statusItemVisibilityChanged = { [weak self] in self?.updateStatusItemVisibility() }
        store.noteHiddenByUser = { [weak self] in
            self?.hiddenByUser = true
            self?.dockHandleWindow?.orderOut(nil)
        }
        store.dailyReminderChanged = { [weak self] in self?.scheduleDailyReminder() }
        let pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        pressureSource.setEventHandler { [weak self] in
            Task { @MainActor in self?.store.handleMemoryPressure() }
        }
        pressureSource.resume()
        memoryPressureSource = pressureSource
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.collapseExpandedEdgeDockIfNeeded()
            }
        }
        // Polling the pointer works even while this nonactivating panel is not the frontmost app.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateHover() }
        }
        dockTrackingTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateDockHandlePosition() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(frontmostAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeSpaceChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let initialApp = externalFrontmostApplication() ??
            topmostVisibleApplication(excluding: [ownProcessID])
        if let initialApp {
            synchronizeAppContext(with: initialApp, force: true)
        } else {
            showExplicitNoteWithoutAppWindow()
        }
        deliverDailyReminderIfDue()
        scheduleDailyReminder()
    }

    private func updateHover() {
        guard let window else { return }
        let frame = store.isHovering ? window.frame.insetBy(dx: -10, dy: -10) : window.frame
        let hovering = frame.contains(NSEvent.mouseLocation)
        if store.isHovering != hovering { store.isHovering = hovering }
    }

    @objc private func frontmostAppChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        contextApp = app
        store.handleActivatedApp(app)
        scheduleFullscreenVisibilityRefresh()
    }

    @objc private func activeSpaceChanged(_ notification: Notification) {
        // The new Space's windows may not be listed until its transition completes.
        scheduleFullscreenVisibilityRefresh()
    }

    @objc private func systemDidWake(_ notification: Notification) {
        deliverDailyReminderIfDue()
        scheduleDailyReminder()
    }

    private func scheduleFullscreenVisibilityRefresh() {
        visibilityTask?.cancel()
        visibilityTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.refreshFullscreenVisibility()
        }
    }

    private func makeDockHandleWindow() -> AppDockHandlePanel {
        let handle = AppDockHandlePanel(
            contentRect: NSRect(origin: .zero, size: dockHandleSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        handle.title = "展开情境便签"
        handle.isOpaque = false
        handle.backgroundColor = .clear
        handle.hasShadow = true
        handle.isFloatingPanel = true
        handle.hidesOnDeactivate = false
        handle.becomesKeyOnlyIfNeeded = true
        handle.onClick = { [weak self] in self?.revealDockedNote() }
        return handle
    }

    private func refreshFullscreenVisibility() {
        applyWindowBehavior(for: activeContextApplication())
    }

    private func externalFrontmostApplication() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }

    private func activeContextApplication() -> NSRunningApplication? {
        guard let frontmostApp = externalFrontmostApplication() else { return contextApp }
        guard let contextApp,
              contextApp.processIdentifier != frontmostApp.processIdentifier,
              appWindowAnchor(for: frontmostApp) == nil,
              appWindowAnchor(for: contextApp) != nil else { return frontmostApp }
        // A minimized App can remain NSWorkspace's frontmost application briefly.
        // Keep following the visible window behind it until that App has a window again.
        return contextApp
    }

    private func synchronizeAppContext(with app: NSRunningApplication? = nil,
                                       force: Bool = false) {
        guard let app = app ?? activeContextApplication() else { return }
        let appChanged = contextApp?.processIdentifier != app.processIdentifier
        let mayDock = store.dockAssociatedApps && store.hasEnabledAssociation(for: app.bundleIdentifier)
        let now = contextClock.now
        // A Space change can be reported before the new window bounds are ready.
        // Recheck even when the same unassociated app stays active, at a slower rate
        // than the existing dock tracking loop.
        if !force && !appChanged && !mayDock && !edgeDockEligible,
           let nextFullscreenCheck, now < nextFullscreenCheck { return }
        nextFullscreenCheck = now.advanced(by: .seconds(1))

        let anchor = appWindowAnchor(for: app)
        let policy = resolvedWindowPolicy(for: app, anchor: anchor)
        let dockingIsOutOfSync = policy.usesDock
            ? (!edgeDockEligible || edgeDockApp?.processIdentifier != app.processIdentifier)
            : edgeDockEligible
        guard force || appChanged || policy != windowPolicy || dockingIsOutOfSync else { return }

        contextApp = app
        if force || appChanged { store.handleActivatedApp(app) }
        applyWindowBehavior(policy, app: app, anchor: anchor)
    }

    private func applyWindowBehavior(for app: NSRunningApplication?) {
        let anchor = appWindowAnchor(for: app)
        applyWindowBehavior(resolvedWindowPolicy(for: app, anchor: anchor), app: app, anchor: anchor)
    }

    private func resolvedWindowPolicy(for app: NSRunningApplication?, anchor: AppWindowAnchor?) -> NoteWindowPolicy {
        NoteWindowPolicy(isFullscreen: anchor.map(isFullscreen) ?? false,
                         allowsFullscreen: store.showInFullscreen(for: app?.bundleIdentifier),
                         showOnAllSpaces: store.showOnAllSpaces,
                         alwaysOnTop: store.alwaysOnTop,
                         dockingEnabled: store.dockAssociatedApps,
                         hasDockTarget: anchor != nil && store.hasEnabledAssociation(for: app?.bundleIdentifier))
    }

    private func applyWindowBehavior(_ policy: NoteWindowPolicy, app: NSRunningApplication?, anchor: AppWindowAnchor?) {
        if anchor == nil, let app, edgeDockEligible, !hiddenByUser,
           edgeDockApp?.processIdentifier == app.processIdentifier {
            handleMissingDockedAppWindow(excluding: app.processIdentifier)
            return
        }

        windowPolicy = policy
        if policy.hidesInFullscreen {
            window.orderOut(nil)
            disableAppDocking()
            store.suspendBackgroundRendering()
        }

        let behavior = policy.collectionBehavior
        if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
        if dockHandleWindow?.collectionBehavior != behavior {
            dockHandleWindow?.orderOut(nil)
            if policy.isFullscreen && policy.usesDock {
                // A handle created on a desktop can remain tied to it when a full-screen Space opens.
                dockHandleWindow = makeDockHandleWindow()
                dockHandleDirection = nil
            }
            dockHandleWindow?.collectionBehavior = behavior
        }
        let level = policy.level
        if window.level != level { window.level = level }
        if dockHandleWindow?.level != level { dockHandleWindow?.level = level }

        guard !policy.hidesInFullscreen else { return }

        updateAppDocking(eligible: policy.usesDock, app: app)
        if dailyReminderDeferred, presentDailyReminderIfDue() { return }
        guard !hiddenByUser else {
            window.orderOut(nil)
            dockHandleWindow?.orderOut(nil)
            return
        }

        if edgeDockEligible && !edgeDockExpanded {
            collapseDockedNote(anchor: anchor)
        } else {
            store.resumeBackgroundRendering()
            dockHandleWindow?.orderOut(nil)
            if !window.isVisible {
                if level != .normal {
                    window.orderFrontRegardless()
                } else {
                    window.orderFront(nil)
                }
            }
        }
    }

    private func updateAppDocking(eligible: Bool, app: NSRunningApplication?) {
        guard eligible else {
            disableAppDocking()
            return
        }

        let appChanged = edgeDockApp?.processIdentifier != app?.processIdentifier
        let keepSettingsOpen = !edgeDockEligible && window.isVisible &&
            (store.showingAppearance || store.showingSettings)
        if !edgeDockEligible, expandedEdgeDockFrame == nil || window.isVisible {
            expandedEdgeDockFrame = window.frame
        }
        edgeDockEligible = eligible
        edgeDockApp = app
        if appChanged {
            edgeDockExpanded = keepSettingsOpen
        }
    }

    private func disableAppDocking() {
        let wasDocking = edgeDockEligible
        edgeDockEligible = false
        edgeDockExpanded = false
        edgeDockApp = nil
        dockHandleWindow?.orderOut(nil)
        store.setEdgeDockSide(nil)

        if wasDocking, let frame = expandedEdgeDockFrame {
            changingEdgeDockFrame = true
            window.setFrame(frame, display: true)
            changingEdgeDockFrame = false
        }
    }

    private func collapseDockedNote(anchor: AppWindowAnchor?) {
        guard edgeDockEligible, !edgeDockExpanded, !hiddenByUser else { return }
        window.orderOut(nil)
        store.suspendBackgroundRendering()
        guard let anchor else {
            store.setEdgeDockSide(nil)
            dockHandleWindow?.orderOut(nil)
            return
        }

        let side = preferredDockSide(for: anchor)
        configureDockHandle(for: side, anchor: anchor)
        positionDockHandle(for: anchor, side: side)
        store.setEdgeDockSide(side)
        dockHandleWindow?.orderFrontRegardless()
    }

    private func revealDockedNote() {
        guard edgeDockEligible, windowPolicy?.hidesInFullscreen == false else { return }
        let anchor = appWindowAnchor(for: edgeDockApp)
        let side = store.edgeDockSide ?? anchor.map { preferredDockSide(for: $0) } ?? .right
        let baseFrame = expandedEdgeDockFrame ?? store.restoredFrame() ?? window.frame
        let targetFrame = anchor.map { expandedDockFrame(base: baseFrame, anchor: $0, side: side) }
            ?? baseFrame

        edgeDockExpanded = true
        dockHandleWindow?.orderOut(nil)
        store.setEdgeDockSide(nil)
        store.resumeBackgroundRendering()
        changingEdgeDockFrame = true
        window.setFrame(targetFrame, display: true)
        changingEdgeDockFrame = false
        window.orderFrontRegardless()
    }

    private func collapseExpandedEdgeDockIfNeeded() {
        guard edgeDockEligible, edgeDockExpanded, !hiddenByUser,
              !store.showingAppearance, !store.showingSettings,
              let app = externalFrontmostApplication(),
              app.processIdentifier == edgeDockApp?.processIdentifier else { return }
        let anchor = appWindowAnchor(for: app)
        let policy = resolvedWindowPolicy(for: app, anchor: anchor)
        guard policy.usesDock, let anchor else { return }
        edgeDockExpanded = false
        collapseDockedNote(anchor: anchor)
    }

    private func updateDockHandlePosition() {
        synchronizeAppContext()
        guard edgeDockEligible, !edgeDockExpanded, !hiddenByUser,
              let app = edgeDockApp else { return }
        guard let anchor = appWindowAnchor(for: app) else {
            handleMissingDockedAppWindow(excluding: app.processIdentifier)
            return
        }
        let side = preferredDockSide(for: anchor)
        configureDockHandle(for: side, anchor: anchor)
        positionDockHandle(for: anchor, side: side)
        store.setEdgeDockSide(side)
        if dockHandleWindow?.isVisible != true { dockHandleWindow?.orderFrontRegardless() }
    }

    private func handleMissingDockedAppWindow(excluding processID: pid_t) {
        dockHandleWindow?.orderOut(nil)
        store.setEdgeDockSide(nil)

        if let appBehind = topmostVisibleApplication(excluding: [processID]) {
            contextApp = appBehind
            store.handleActivatedApp(appBehind)
            applyWindowBehavior(for: appBehind)
        } else {
            showExplicitNoteWithoutAppWindow()
        }
    }

    private func topmostVisibleApplication(excluding processIDs: Set<pid_t>) -> NSRunningApplication? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        for info in windows {
            guard let ownerNumber = info[kCGWindowOwnerPID as String] as? NSNumber,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width >= 160, height >= 120 else { continue }
            let ownerPID = ownerNumber.int32Value
            guard ownerPID != ownProcessID, !processIDs.contains(ownerPID),
                  let app = NSRunningApplication(processIdentifier: ownerPID),
                  app.bundleIdentifier != nil else { continue }
            return app
        }
        return nil
    }

    private func showExplicitNoteWithoutAppWindow() {
        applyWindowBehavior(for: nil)
        guard !hiddenByUser else { return }
        window.orderFrontRegardless()
    }

    private func preferredDockSide(for anchor: AppWindowAnchor) -> EdgeDockSide {
        let bounds = anchor.screen.visibleFrame
        let leftSpace = max(0, anchor.frame.minX - bounds.minX)
        let rightSpace = max(0, bounds.maxX - anchor.frame.maxX)
        if let current = store.edgeDockSide {
            let currentSpace = current == .left ? leftSpace : rightSpace
            let otherSpace = current == .left ? rightSpace : leftSpace
            if otherSpace < currentSpace + 80 { return current }
        }
        return leftSpace > rightSpace ? .left : .right
    }

    private func configureDockHandle(for side: EdgeDockSide, anchor: AppWindowAnchor) {
        guard let handle = dockHandleWindow else { return }
        let direction = dockExpansionDirection(for: anchor, side: side)
        guard handle.contentView == nil || dockHandleDirection != direction else { return }
        dockHandleDirection = direction
        handle.contentView = NSHostingView(
            rootView: AppDockHandleView(expansionDirection: direction)
        )
    }

    private func dockExpansionDirection(for anchor: AppWindowAnchor,
                                        side: EdgeDockSide) -> EdgeDockSide {
        let visible = anchor.screen.visibleFrame
        let noteWidth = min((expandedEdgeDockFrame ?? window.frame).width,
                            visible.width - 12)
        let outsideSpace = side == .left
            ? anchor.frame.minX - visible.minX
            : visible.maxX - anchor.frame.maxX
        return outsideSpace >= noteWidth + dockGap ? side :
            (side == .left ? .right : .left)
    }

    private func positionDockHandle(for anchor: AppWindowAnchor, side: EdgeDockSide) {
        guard let handle = dockHandleWindow else { return }
        let visible = anchor.screen.visibleFrame
        let outsideSpace = side == .left
            ? anchor.frame.minX - visible.minX
            : visible.maxX - anchor.frame.maxX
        let x: CGFloat
        if side == .left {
            x = outsideSpace >= dockHandleSize.width + 2
                ? anchor.frame.minX - dockHandleSize.width - 2
                : max(visible.minX, anchor.frame.minX)
        } else {
            x = outsideSpace >= dockHandleSize.width + 2
                ? anchor.frame.maxX + 2
                : min(visible.maxX - dockHandleSize.width,
                      anchor.frame.maxX - dockHandleSize.width)
        }
        let y = min(max(anchor.frame.midY - dockHandleSize.height / 2, visible.minY),
                    max(visible.minY, visible.maxY - dockHandleSize.height))
        handle.setFrame(NSRect(x: x, y: y, width: dockHandleSize.width,
                               height: dockHandleSize.height), display: true)
    }

    private func expandedDockFrame(base: NSRect, anchor: AppWindowAnchor,
                                   side: EdgeDockSide) -> NSRect {
        let visible = anchor.screen.visibleFrame
        let width = min(base.width, visible.width - 12)
        let height = min(base.height, visible.height - 12)
        let outsideSpace = side == .left
            ? anchor.frame.minX - visible.minX
            : visible.maxX - anchor.frame.maxX
        let x: CGFloat
        if side == .left, outsideSpace >= width + dockGap {
            x = anchor.frame.minX - width - dockGap
        } else if side == .right, outsideSpace >= width + dockGap {
            x = anchor.frame.maxX + dockGap
        } else {
            x = side == .left ? visible.minX : visible.maxX - width
        }
        let y = min(max(anchor.frame.midY - height / 2, visible.minY),
                    max(visible.minY, visible.maxY - height))
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func appWindowAnchor(for app: NSRunningApplication?) -> AppWindowAnchor? {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }

        let candidates: [CGRect] = windows.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let x = (bounds["X"] as? NSNumber)?.doubleValue,
                  let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width >= 160, height >= 24 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
        guard let cgFrame = candidates.lazy.filter({ $0.height >= 120 })
            .max(by: { $0.width * $0.height < $1.width * $1.height }) else {
            return nil
        }

        let mappings = NSScreen.screens.compactMap { screen -> (NSScreen, CGRect)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return (screen, CGDisplayBounds(CGDirectDisplayID(number.uint32Value)))
        }
        guard let (screen, displayFrame) = mappings.max(by: {
            $0.1.intersection(cgFrame).width * $0.1.intersection(cgFrame).height <
                $1.1.intersection(cgFrame).width * $1.1.intersection(cgFrame).height
        }), !displayFrame.intersection(cgFrame).isNull else { return nil }

        let windowFrame = frameIncludingFullscreenToolbar(cgFrame, candidates: candidates,
                                                          display: displayFrame,
                                                          safeTop: screen.safeAreaInsets.top)
        let localX = windowFrame.minX - displayFrame.minX
        let localY = windowFrame.minY - displayFrame.minY
        let appKitFrame = NSRect(
            x: screen.frame.minX + localX,
            y: screen.frame.maxY - localY - windowFrame.height,
            width: windowFrame.width,
            height: windowFrame.height
        )
        return AppWindowAnchor(frame: appKitFrame, screen: screen)
    }

    private func frameIncludingFullscreenToolbar(_ body: CGRect, candidates: [CGRect],
                                                 display: CGRect, safeTop: CGFloat) -> CGRect {
        // Chrome can expose its toolbar and full-screen content as separate windows.
        // Only combine a narrow top strip with a body reaching the bottom of the display.
        let tolerance: CGFloat = 4
        guard body.width >= display.width * 0.95,
              abs(body.minX - display.minX) <= tolerance,
              abs(body.maxX - display.maxX) <= tolerance,
              abs(body.maxY - display.maxY) <= tolerance,
              body.height < display.height * 0.90 else { return body }

        guard let toolbar = candidates.first(where: { candidate in
            abs(candidate.minX - body.minX) <= tolerance &&
                abs(candidate.maxX - body.maxX) <= tolerance &&
                candidate.minY >= display.minY - tolerance &&
                candidate.minY <= display.minY + safeTop + tolerance &&
                candidate.minY < body.minY &&
                candidate.maxY >= body.minY - tolerance &&
                candidate.maxY <= body.minY + candidate.height * 0.5 &&
                candidate.height <= display.height * 0.25
        }) else { return body }
        return body.union(toolbar)
    }

    private func isFullscreen(_ anchor: AppWindowAnchor) -> Bool {
        let display = anchor.screen.frame
        let intersection = anchor.frame.intersection(display)
        return !intersection.isNull &&
            intersection.width / display.width >= 0.95 &&
            intersection.height / display.height >= 0.90
    }

    private func installMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(
            title: "关于情境便签",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = NSApp
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "便签与 App 关联…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出情境便签", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key, modifiers): (String, Selector, String, NSEvent.ModifierFlags) in [
            ("撤销", Selector(("undo:")), "z", [.command]),
            ("重做", Selector(("redo:")), "z", [.command, .shift]),
            ("剪切", #selector(NSText.cut(_:)), "x", [.command]),
            ("复制", #selector(NSText.copy(_:)), "c", [.command]),
            ("粘贴", #selector(NSText.paste(_:)), "v", [.command]),
            ("全选", #selector(NSText.selectAll(_:)), "a", [.command])
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            editMenu.addItem(item)
        }
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "帮助")
        let guideItem = NSMenuItem(title: "情境便签使用说明…", action: #selector(showHelp(_:)), keyEquivalent: "")
        guideItem.target = self
        helpMenu.addItem(guideItem)
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.mainMenu = mainMenu
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "note.text", accessibilityDescription: "情境便签")
        let menu = NSMenu()
        menu.delegate = self
        let visibilityItem = NSMenuItem(title: "隐藏便签", action: #selector(toggleNoteVisibility(_:)), keyEquivalent: "")
        visibilityItem.target = self
        menu.addItem(visibilityItem)
        noteVisibilityMenuItem = visibilityItem
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(showSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出情境便签", action: #selector(quit(_:)), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    private func updateStatusItemVisibility() {
        if store.showStatusItem {
            if statusItem == nil { installStatusItem() }
            NSApp.setActivationPolicy(.accessory)
        } else if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
            noteVisibilityMenuItem = nil
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        noteVisibilityMenuItem?.title = noteIsVisible ? "隐藏便签" : "显示便签"
    }

    @objc private func toggleNoteVisibility(_ sender: Any?) {
        if noteIsVisible {
            store.hideNote()
        } else {
            showNote()
        }
    }

    private var noteIsVisible: Bool {
        window.isVisible || dockHandleWindow?.isVisible == true
    }

    @discardableResult
    private func showNote() -> Bool {
        refreshFullscreenVisibility()
        hiddenByUser = false
        guard windowPolicy?.hidesInFullscreen == false else { return false }
        revealNoteWithCurrentPolicy()
        return true
    }

    private func revealNoteWithCurrentPolicy() {
        hiddenByUser = false
        store.resumeBackgroundRendering()
        if edgeDockEligible {
            revealDockedNote()
        } else {
            window.orderFrontRegardless()
        }
    }

    private func scheduleDailyReminder() {
        updateDailyReminderActivity()
        dailyReminderTimer?.invalidate()
        dailyReminderTimer = nil
        guard store.dailyReminderEnabled else {
            updateSystemFallbackReminders(startingAt: nil)
            return
        }

        var components = DateComponents()
        components.hour = store.dailyReminderMinuteOfDay / 60
        components.minute = store.dailyReminderMinuteOfDay % 60
        components.second = 0
        guard let fireDate = Calendar.current.nextDate(
            after: Date(),
            matching: components,
            matchingPolicy: .nextTime,
            direction: .forward
        ) else { return }
        updateSystemFallbackReminders(startingAt: fireDate)

        let timer = Timer(fireAt: fireDate, interval: 0, target: self,
                          selector: #selector(handleDailyReminder(_:)),
                          userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        dailyReminderTimer = timer
    }

    private func updateSystemFallbackReminders(startingAt fireDate: Date?) {
        let center = UNUserNotificationCenter.current()
        let identifiers = (0..<30).map { "contextnote.daily-reminder.\($0)" }
        fallbackReminderTask?.cancel()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        guard let fireDate else {
            store.dailyReminderFallbackMessage = nil
            return
        }

        fallbackReminderTask = Task { [weak self] in
            do {
                let allowed = try await center.requestAuthorization(options: [.alert, .sound])
                guard !Task.isCancelled, let self,
                      self.store.dailyReminderEnabled else { return }
                guard allowed else {
                    self.store.dailyReminderFallbackMessage = "需要允许通知，才能在 App 不运行时继续提醒"
                    return
                }

                let calendar = Calendar.current
                for dayOffset in 0..<30 {
                    guard !Task.isCancelled,
                          let reminderDate = calendar.date(byAdding: .day,
                                                           value: dayOffset,
                                                           to: fireDate),
                          let fallbackDate = calendar.date(byAdding: .minute,
                                                           value: 5,
                                                           to: reminderDate) else { continue }
                    let content = UNMutableNotificationContent()
                    content.title = "情境便签"
                    content.body = "今天的便签还没有出现，点一下看看今天的计划。"
                    content.sound = .default
                    let dateComponents = calendar.dateComponents(
                        [.year, .month, .day, .hour, .minute],
                        from: fallbackDate
                    )
                    let request = UNNotificationRequest(
                        identifier: identifiers[dayOffset],
                        content: content,
                        trigger: UNCalendarNotificationTrigger(
                            dateMatching: dateComponents,
                            repeats: false
                        )
                    )
                    try await center.add(request)
                }
                self.store.dailyReminderFallbackMessage = nil
            } catch {
                self?.store.dailyReminderFallbackMessage = "系统通知当前已关闭，需要在系统设置中允许"
            }
        }
    }

    @objc private func handleDailyReminder(_ timer: Timer) {
        guard store.dailyReminderEnabled else { return }
        deliverDailyReminderIfDue()
        scheduleDailyReminder()
    }

    private func deliverDailyReminderIfDue() {
        guard store.dailyReminderIsDue() else { return }
        refreshFullscreenVisibility()
        _ = presentDailyReminderIfDue()
    }

    private func presentDailyReminderIfDue() -> Bool {
        dailyReminderDeferred = false
        guard store.dailyReminderIsDue() else { return false }
        guard windowPolicy?.hidesInFullscreen == false else {
            dailyReminderDeferred = true
            return false
        }
        store.markDailyReminderDelivered()
        revealNoteWithCurrentPolicy()
        return true
    }

    private func updateDailyReminderActivity() {
        if store.dailyReminderEnabled {
            guard dailyReminderActivity == nil else { return }
            dailyReminderActivity = ProcessInfo.processInfo.beginActivity(
                options: [.automaticTerminationDisabled, .suddenTerminationDisabled],
                reason: "等待每日提醒"
            )
        } else if let activity = dailyReminderActivity {
            ProcessInfo.processInfo.endActivity(activity)
            dailyReminderActivity = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if windowPolicy?.hidesInFullscreen == true || !window.isVisible { showNote() }
        return true
    }

    @objc private func quit(_ sender: Any?) { NSApp.terminate(nil) }

    @objc private func showSettings(_ sender: Any?) {
        guard showNote() else { return }
        store.showingSettings = true
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func showHelp(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "情境便签使用说明"
        alert.informativeText = """
        • 点击正文即可编辑；文字会自动保存。
        • 从便签顶部拖动窗口，从右下角调整大小。
        • 锁定按钮只锁定正文，任务完成按钮仍可使用。
        • 齿轮用于管理便签和 App 关联，画笔用于调整外观。
        • 左上角叉号只隐藏便签；右键叉号可以退出 App。
        • 显示菜单栏图标时会隐藏 Dock 图标；关闭菜单栏图标时会恢复 Dock 图标。
        • 按 Command-Q，或从 Dock、菜单栏菜单中退出 App。
        """
        alert.addButton(withTitle: "知道了")
        alert.window.level = .floating
        alert.runModal()
    }

    func windowDidMove(_ notification: Notification) { persistFrame() }
    func windowDidResize(_ notification: Notification) {
        if let window { store.updateBackgroundDecodeLimit(for: window) }
        persistFrame()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        store.flushText()
        fallbackReminderTask?.cancel()
        dockTrackingTimer?.invalidate()
        dockTrackingTimer = nil
        dockHandleWindow?.orderOut(nil)
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let activity = dailyReminderActivity {
            ProcessInfo.processInfo.endActivity(activity)
            dailyReminderActivity = nil
        }
    }

    private func persistFrame() {
        guard let window, !changingEdgeDockFrame, store.edgeDockSide == nil else { return }
        if edgeDockEligible && edgeDockExpanded {
            expandedEdgeDockFrame = window.frame
        }
        store.save(frame: window.frame)
    }
}

@main
enum ContextNoteApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
