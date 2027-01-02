import AppKit
import Combine
import SwiftUI

final class WidgetWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var state: AppState!
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var widgetWindow: WidgetWindow!
    private var settingsWindow: NSWindow?
    private var isScreenLockedOrAsleep = false
    private var isSnappingFrame = false
    private var visibilityCheckTask: Task<Void, Never>?

    private let frameKey = "GPhotoWidget.WindowFrame.v1"

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupEditMenu()

        state = AppState()
        state.onWindowStyleUpdate = { [weak self] in
            self?.applyWidgetWindowBehavior()
        }
        state.onResizePreset = { [weak self] size in
            self?.resizeWidget(to: size)
        }
        state.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }
        state.checkWidgetVisible = { [weak self] in
            self?.isWidgetActuallyVisible() ?? true
        }

        setupWidgetWindow()
        setupVisibilityObservers()
        updateDesktopFocusState()
        setupMenuBar()

        // If no albums configured yet, also show Settings on first launch
        if state.settings.albums.isEmpty {
            openSettingsWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.flushPlaybackStateNow()
    }

    /// Enables Cmd+C / Cmd+V / Cmd+X / Cmd+A inside Settings text fields for LSUIElement menu bar apps.
    private func setupEditMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit GPhotoWidget", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Widget Window

    private func setupWidgetWindow() {
        let initialFrame = loadSavedFrame() ?? defaultWidgetFrame()

        let window = WidgetWindow(
            contentRect: initialFrame,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        window.delegate = self
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.minSize = NSSize(width: 186, height: 186)
        window.maxSize = NSSize(width: 1200, height: 1200)
        window.contentView = NSHostingView(rootView: WidgetView(state: state))

        self.widgetWindow = window
        syncWidgetBackingScale()
        applyWidgetWindowBehavior()
        window.orderFront(nil)
    }

    private func syncWidgetBackingScale() {
        guard let window = widgetWindow else { return }
        let scale = window.backingScaleFactor
        let contentSize = window.contentView?.bounds.size ?? window.frame.size
        let innerW = max(120, contentSize.width - 16)
        let innerH = max(120, contentSize.height - 16)
        state.updateWidgetPixelSize(width: innerW, height: innerH, backingScale: scale)
    }

    private func applyWidgetWindowBehavior() {
        guard let window = widgetWindow else { return }

        switch state.settings.windowPlacement {
        case .desktop:
            // Sits right on the desktop wallpaper behind normal windows, and hides automatically during Mission Control (.transient)
            let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
            window.level = NSWindow.Level(rawValue: desktopLevel)
            window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        case .floating:
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        }

        window.isMovableByWindowBackground = !state.settings.isPositionLocked
        if state.settings.isPositionLocked {
            window.styleMask.remove(.resizable)
        } else {
            window.styleMask.insert(.resizable)
        }
    }

    private func resizeWidget(to size: CGSize) {
        guard let window = widgetWindow else { return }
        let old = window.frame
        let newOrigin = NSPoint(
            x: old.origin.x,
            y: old.maxY - size.height
        )
        let newFrame = NSRect(origin: newOrigin, size: size)
        window.setFrame(newFrame, display: true, animate: true)
        saveFrame(newFrame)
    }

    private func defaultWidgetFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size: CGFloat = 320
        return NSRect(
            x: screen.maxX - size - 32,
            y: screen.maxY - size - 32,
            width: size,
            height: size
        )
    }

    private func saveFrame(_ frame: NSRect) {
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: frameKey)
    }

    private func loadSavedFrame() -> NSRect? {
        guard let str = UserDefaults.standard.string(forKey: frameKey) else { return nil }
        let rect = NSRectFromString(str)
        guard rect.width >= 150, rect.height >= 150 else { return nil }
        return rect
    }

    func windowDidMove(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == widgetWindow else { return }
        if !isSnappingFrame && !NSEvent.modifierFlags.contains(.option) {
            let snapped = snapToScreenEdges(win.frame, on: win.screen ?? NSScreen.main)
            if snapped.origin != win.frame.origin {
                isSnappingFrame = true
                win.setFrameOrigin(snapped.origin)
                isSnappingFrame = false
                saveFrame(snapped)
                return
            }
        }
        saveFrame(win.frame)
    }

    /// Gently snaps the widget card to standard macOS 16pt desktop margins when dragged near screen edges.
    private func snapToScreenEdges(_ frame: NSRect, on screen: NSScreen?) -> NSRect {
        guard let visible = screen?.visibleFrame else { return frame }
        // Card has 8pt transparent shadow padding inside the window, so window edge at +8pt = 16pt visible margin
        let pad: CGFloat = 8
        let threshold: CGFloat = 14
        var origin = frame.origin

        let leftTarget = visible.minX + pad
        let rightTarget = visible.maxX - frame.width - pad
        let bottomTarget = visible.minY + pad
        let topTarget = visible.maxY - frame.height - pad

        if abs(origin.x - leftTarget) <= threshold {
            origin.x = leftTarget
        } else if abs(origin.x - rightTarget) <= threshold {
            origin.x = rightTarget
        }

        if abs(origin.y - topTarget) <= threshold {
            origin.y = topTarget
        } else if abs(origin.y - bottomTarget) <= threshold {
            origin.y = bottomTarget
        }

        return NSRect(origin: origin, size: frame.size)
    }

    func windowDidResize(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == widgetWindow else { return }
        saveFrame(win.frame)
        syncWidgetBackingScale()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == widgetWindow else { return }
        syncWidgetBackingScale()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == widgetWindow else { return }
        syncWidgetBackingScale()
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == settingsWindow else { return }
        // Release the Settings SwiftUI view tree & backing buffers when closed (~10-20 MB RAM saved)
        win.contentView = nil
        win.delegate = nil
        settingsWindow = nil
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win == widgetWindow else { return }
        recheckVisibility()
    }

    // MARK: - Smart Visibility & Power Observers

    private func setupVisibilityObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter

        wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = true
                self?.state.flushPlaybackStateNow()
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = true
                self?.state.flushPlaybackStateNow()
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = true
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = false
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = false
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = false
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recheckVisibility()
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateDesktopFocusState()
                self?.scheduleVisibilityRecheck()
            }
        }

        let distCenter = DistributedNotificationCenter.default()
        distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = true
                self?.recheckVisibility()
            }
        }
        distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLockedOrAsleep = false
                self?.recheckVisibility()
            }
        }
    }

    private func updateDesktopFocusState() {
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let desktopFocused = (frontBundle == nil || frontBundle == "com.apple.finder" || frontBundle == Bundle.main.bundleIdentifier)
        if state.isDesktopActive != desktopFocused {
            state.isDesktopActive = desktopFocused
        }
    }

    private func scheduleVisibilityRecheck() {
        guard state.settings.autoPauseWhenHidden else { return }
        visibilityCheckTask?.cancel()
        visibilityCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            self?.recheckVisibility()
        }
    }

    private func recheckVisibility() {
        visibilityCheckTask?.cancel()
        guard state.settings.autoPauseWhenHidden else {
            if state.isAutoPausedByVisibility {
                state.updateVisibilityState(isVisibleOnScreen: true)
            }
            return
        }
        state.updateVisibilityState(isVisibleOnScreen: isWidgetActuallyVisible())
    }

    /// Returns true only when the widget is actually visible to the user (not asleep/locked,
    /// not hidden behind a fullscreen Space, and not completely covered by normal app windows).
    private func isWidgetActuallyVisible() -> Bool {
        guard !isScreenLockedOrAsleep,
              let window = widgetWindow,
              state.isWidgetVisible,
              window.isVisible,
              window.occlusionState.contains(.visible) else {
            return false
        }

        // In Floating mode the widget stays above normal windows, so occlusionState is sufficient.
        guard state.settings.windowPlacement == .desktop else {
            return true
        }

        // Convert the inner visible card rect (excluding transparent shadow padding) to CoreGraphics coordinates.
        guard let primaryHeight = NSScreen.screens.first?.frame.height else {
            return true
        }
        let innerAppKit = window.frame.insetBy(dx: 12, dy: 12)
        guard innerAppKit.width > 10, innerAppKit.height > 10 else { return true }

        let cgWidgetRect = CGRect(
            x: innerAppKit.minX,
            y: primaryHeight - innerAppKit.maxY,
            width: innerAppKit.width,
            height: innerAppKit.height
        )

        // Sample a 3x3 grid across the widget card; if all 9 points are covered by normal app windows,
        // the user cannot see the widget on the desktop.
        let samplePoints: [CGPoint] = [0.15, 0.5, 0.85].flatMap { fx in
            [0.15, 0.5, 0.85].map { fy in
                CGPoint(
                    x: cgWidgetRect.minX + cgWidgetRect.width * fx,
                    y: cgWidgetRect.minY + cgWidgetRect.height * fy
                )
            }
        }

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var coveringRects: [CGRect] = []

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.2 { continue }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownPID { continue }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               rect.intersects(cgWidgetRect) {
                coveringRects.append(rect)
            }
        }

        if coveringRects.isEmpty {
            return true
        }

        let allPointsCovered = samplePoints.allSatisfy { pt in
            coveringRects.contains { $0.contains(pt) }
        }
        return !allPointsCovered
    }

    // MARK: - Menu Bar (lazy rebuild on open — zero idle allocations)

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "GPhotoWidget")
            button.image?.isTemplate = true
        }
        statusMenu = NSMenu()
        statusMenu.delegate = self
        statusItem.menu = statusMenu
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu == statusMenu else { return }
        populateMenu(menu)
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusText: String
        if state.isSyncing {
            statusText = "Syncing albums..."
        } else if !state.isOnline {
            statusText = "Offline · Waiting for Wi-Fi"
        } else if state.totalPhotos > 0 {
            var suffix = ""
            if state.settings.pauseInLowPowerMode && state.isLowPowerMode {
                suffix = " · Low Power"
            } else if state.settings.autoPauseWhenHidden && state.isAutoPausedByVisibility {
                suffix = " · Auto-paused"
            }
            statusText = "\(state.currentIndex + 1)/\(state.totalPhotos) photos (\(state.totalActiveAlbums) albums)\(suffix)"
        } else {
            statusText = "No active photos"
        }
        let headerItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        let nextItem = NSMenuItem(title: "Next Photo", action: #selector(menuNext), keyEquivalent: "")
        nextItem.target = self
        nextItem.isEnabled = state.totalPhotos > 1
        menu.addItem(nextItem)

        let prevItem = NSMenuItem(title: "Previous Photo", action: #selector(menuPrev), keyEquivalent: "")
        prevItem.target = self
        prevItem.isEnabled = state.totalPhotos > 1
        menu.addItem(prevItem)

        let pauseTitle = state.settings.isPaused ? "Resume Slideshow" : "Pause Slideshow"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(menuTogglePause), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let refreshItem = NSMenuItem(title: "Refresh Albums Now", action: #selector(menuRefresh), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.isEnabled = !state.isSyncing && !state.settings.albums.isEmpty
        menu.addItem(refreshItem)

        if !state.settings.albums.isEmpty {
            let jumpItem = NSMenuItem(title: "Jump to Album", action: nil, keyEquivalent: "")
            let jumpMenu = NSMenu()
            for album in state.settings.albums {
                let item = NSMenuItem(title: album.displayName, action: #selector(menuJumpToAlbum(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = album.id
                item.state = (state.currentPhoto?.albumId == album.id) ? .on : .off
                jumpMenu.addItem(item)
            }
            jumpItem.submenu = jumpMenu
            menu.addItem(jumpItem)
        }

        menu.addItem(.separator())

        let shuffleItem = NSMenuItem(title: "Shuffle", action: #selector(menuToggleShuffle), keyEquivalent: "")
        shuffleItem.target = self
        shuffleItem.state = state.settings.isShuffled ? .on : .off
        menu.addItem(shuffleItem)

        if state.settings.isShuffled && state.totalPhotos > 1 {
            let reshuffleItem = NSMenuItem(title: "Reshuffle Queue", action: #selector(menuReshuffle), keyEquivalent: "")
            reshuffleItem.target = self
            menu.addItem(reshuffleItem)
        }

        let skipVideosItem = NSMenuItem(title: "Skip Videos (Photos Only)", action: #selector(menuToggleSkipVideos), keyEquivalent: "")
        skipVideosItem.target = self
        skipVideosItem.state = state.settings.skipVideos ? .on : .off
        menu.addItem(skipVideosItem)

        let lockItem = NSMenuItem(title: "Lock Widget Position", action: #selector(menuToggleLock), keyEquivalent: "")
        lockItem.target = self
        lockItem.state = state.settings.isPositionLocked ? .on : .off
        menu.addItem(lockItem)

        let visibleItem = NSMenuItem(
            title: state.isWidgetVisible ? "Hide Widget" : "Show Widget",
            action: #selector(menuToggleVisible),
            keyEquivalent: ""
        )
        visibleItem.target = self
        menu.addItem(visibleItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings & Albums...", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuNext() { state.nextPhoto() }
    @objc private func menuPrev() { state.previousPhoto() }
    @objc private func menuTogglePause() { state.togglePause() }
    @objc private func menuRefresh() { Task { await state.refreshAllAlbums() } }
    @objc private func menuJumpToAlbum(_ sender: NSMenuItem) {
        if let albumID = sender.representedObject as? UUID {
            state.playAlbum(id: albumID)
        }
    }
    @objc private func menuToggleShuffle() { state.toggleShuffle() }
    @objc private func menuReshuffle() { state.reshuffleNow() }
    @objc private func menuToggleSkipVideos() { state.toggleSkipVideos() }
    @objc private func menuToggleLock() { state.settings.isPositionLocked.toggle() }

    @objc private func menuToggleVisible() {
        state.isWidgetVisible.toggle()
        if state.isWidgetVisible {
            widgetWindow.orderFront(nil)
        } else {
            widgetWindow.orderOut(nil)
        }
    }

    @objc private func menuOpenSettings() {
        openSettingsWindow()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Settings Window

    func openSettingsWindow() {
        if let existing = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 485),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "GPhotoWidget — Settings & Albums"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SettingsView(state: state))
        self.settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
