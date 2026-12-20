import ApplicationServices
import Cocoa
import Defaults
import Sparkle
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    private var dockObserver: DockObserver?
    private var appClosureObserver: WindowManipulationObservers?
    private var windowSeeder: WindowSeeder?
    private var previewCoordinator: SharedPreviewWindowCoordinator?
    private var keybindHelper: KeybindHelper?
    private var windowGestureController: WindowGestureController?
    private var activeAppIndicator: ActiveAppIndicatorCoordinator?
    private var dockLocker: DockLocker?
    private var statusBarItem: NSStatusItem?
    private let windowActionsMenu = WindowActionsMenuController()
    private var updaterController: SPUStandardUpdaterController
    @ObservedObject var updaterState: UpdaterState

    var updater: SPUUpdater {
        updaterController.updater
    }

    #if DEBUG
        private var debugHarness: DebugTestHarness?
    #endif
    private var cinematicOverlay: CinematicOverlay?
    private var onboardingWindow: NSWindow?
    private var settingsManager: SettingsManager?

    override init() {
        let state = UpdaterState()
        updaterState = state

        let anUpdaterController = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: state, userDriverDelegate: nil)
        updaterController = anUpdaterController

        state.updater = anUpdaterController.updater

        super.init()

        settingsManager = SettingsManager(updaterState: state)
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        applyAppearanceMode(Defaults[.appAppearanceMode])

        reconcileImagePreviewWithPermission()

        // Set global AX timeout to prevent hangs from unresponsive apps
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleSystemWake),
                name: name,
                object: nil
            )
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        if Defaults[.showMenuBarIcon] {
            setupMenuBar()
        } else {
            removeMenuBar()
        }

        MediaRemoteService.shared.activate()
        ScreenReservations.shared.start()
        DockBarController.shared.start()

        if !Defaults[.launched] {
            handleFirstTimeLaunch()
        } else {
            let currentPreviewCoordinator = SharedPreviewWindowCoordinator()
            previewCoordinator = currentPreviewCoordinator

            let dockObs = DockObserver(previewCoordinator: currentPreviewCoordinator)
            dockObserver = dockObs

            appClosureObserver = WindowManipulationObservers(previewCoordinator: currentPreviewCoordinator)

            if Defaults[.enableWindowSwitcher] || Defaults[.enableCmdTabEnhancements] {
                keybindHelper = KeybindHelper(previewCoordinator: currentPreviewCoordinator)
            }

            if Defaults[.enableWindowGestures] {
                windowGestureController = WindowGestureController(previewCoordinator: currentPreviewCoordinator) { [weak self] event in
                    self?.keybindHelper?.handleGestureSwitcher(event)
                }
            }

            if Defaults[.showActiveAppIndicator] {
                activeAppIndicator = ActiveAppIndicatorCoordinator()
            }

            NSScreen.migrateScreenIdentifier(.lockedDockScreenIdentifier)
            NSScreen.migrateScreenIdentifier(.pinnedScreenIdentifier)
            if Defaults[.enableDockLocking] {
                dockLocker = DockLocker()
            }
        }

        Task(priority: .high) { [weak self] in
            guard self != nil else { return }

            await WindowUtil.updateAllWindowsInCurrentSpace()
        }

        // Cold-start: seed all windows (including minimized and other Spaces) and start live AX tracker
        let seeder = WindowSeeder()
        seeder.run()
        windowSeeder = seeder

        if Defaults[.reopenSettingsAfterRestart] {
            Defaults[.reopenSettingsAfterRestart] = false
            openSettingsWindow(nil)
        }

        #if DEBUG
            debugHarness = DebugTestHarness(hooks: .init(
                simulateWake: { [weak self] in self?.handleSystemWake() },
                resetKeybind: { [weak self] in self?.keybindHelper?.reset() },
                switcherSessionActive: { [weak self] in self?.previewCoordinator?.windowSwitcherCoordinator.isKeybindSessionActive ?? false },
                previewVisible: { [weak self] in self?.previewCoordinator?.isVisible ?? false },
                previewWindowCount: { [weak self] in self?.previewCoordinator?.windowSwitcherCoordinator.windows.count ?? 0 }
            ))
        #endif
    }

    // Clear the onboarding skip's disableImagePreview only when permission was newly granted since last launch, so skip-then-grant users get previews back without overriding a deliberate "Always use compact mode" choice.
    private func reconcileImagePreviewWithPermission() {
        let hasPermission = WindowUtil.hasScreenRecordingPermission()
        let hadPermission = Defaults[.lastKnownScreenRecordingPermission]
        Defaults[.lastKnownScreenRecordingPermission] = hasPermission

        if hasPermission, !hadPermission, Defaults[.disableImagePreview] {
            Defaults[.disableImagePreview] = false
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if reopenEventIsFromSystemContextDaemon() {
            DebugLogger.log("Reopen", details: "Ignoring reopen event from system context daemon")
            return false
        }
        openSettingsWindow(nil)
        return false
    }

    private func reopenEventIsFromSystemContextDaemon() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              pid > 0
        else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return String(cString: buffer).hasSuffix("/intelligencecontextd")
    }

    func applicationWillTerminate(_ notification: Notification) {
        wakeRecoveryTask?.cancel()
        WindowUtil.saveWindowOrderFromCache()
        URLCache.shared.removeAllCachedResponses()
    }

    func setupMenuBar() {
        guard statusBarItem == nil else { return }

        statusBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = statusBarItem?.button else {
            print("Failed to create status bar button")
            return
        }

        if let icon = NSImage(named: .logo) {
            let iconSize = NSStatusBar.system.thickness * 0.9
            let resizedIcon = icon.resizedToFit(in: NSSize(width: iconSize, height: iconSize))
            resizedIcon.isTemplate = true
            button.image = resizedIcon
        } else {
            print("Failed to load icon")
        }

        button.action = #selector(statusBarButtonClicked(_:))
        button.target = self

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: String(localized: "Open Settings"), action: #selector(openSettingsWindow(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        let actionsItem = NSMenuItem(title: windowActionsMenu.menu.title, action: nil, keyEquivalent: "")
        actionsItem.submenu = windowActionsMenu.menu
        menu.addItem(actionsItem)
        menu.addItem(NSMenuItem.separator())
        let barItem = NSMenuItem(title: "Dock on All Monitors", action: #selector(toggleDockBar(_:)), keyEquivalent: "")
        barItem.target = self
        menu.addItem(barItem)
        let barMainItem = NSMenuItem(title: "Also on Screen with macOS Dock", action: #selector(toggleDockBarMainScreen(_:)), keyEquivalent: "")
        barMainItem.target = self
        menu.addItem(barMainItem)
        let moveItem = NSMenuItem(title: "Move All Windows To", action: nil, keyEquivalent: "")
        let moveMenu = NSMenu(title: "Move All Windows To")
        moveMenu.delegate = self // filled in with the connected monitors each time it opens
        moveItem.submenu = moveMenu
        menu.addItem(moveItem)
        let sizeItem = NSMenuItem(title: "Dock Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu(title: "Dock Size")
        for (name, value) in [("Small", 36.0), ("Medium", 48.0), ("Large", 64.0), ("Extra Large", 80.0)] {
            let item = NSMenuItem(title: "\(name) (\(Int(value)) pt)", action: #selector(setDockSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)
        let minimizeItem = NSMenuItem(title: "Minimize Dock Bars", action: #selector(toggleDockMinimized(_:)), keyEquivalent: "")
        minimizeItem.target = self
        menu.addItem(minimizeItem)
        let guardItem = NSMenuItem(title: "Keep Windows Above Dock", action: #selector(toggleWindowGuard(_:)), keyEquivalent: "")
        guardItem.target = self
        menu.addItem(guardItem)
        let hideDockItem = NSMenuItem(title: "Hide macOS Dock", action: #selector(toggleSystemDock(_:)), keyEquivalent: "")
        hideDockItem.target = self
        menu.addItem(hideDockItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Original Source Code (DockDoor)", action: #selector(openSourcePage), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Restart DockX"), action: #selector(restartAppWrapper), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: String(localized: "Quit DockX"), action: #selector(quitAppWrapper), keyEquivalent: "q"))
        button.menu = menu
    }

    func removeMenuBar() {
        guard let statusBarItem else { return }
        NSStatusBar.system.removeStatusItem(statusBarItem)
        self.statusBarItem = nil
    }

    @objc func statusBarButtonClicked(_ sender: Any?) {
        if let button = statusBarItem?.button {
            button.menu?.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
        }
    }

    @objc private func toggleDockBar(_ sender: NSMenuItem) {
        DockBarController.shared.setEnabled(!DockBarController.shared.isEnabled)
    }

    @objc private func toggleDockBarMainScreen(_ sender: NSMenuItem) {
        DockBarController.shared.setIncludeDockScreen(!DockBarController.shared.includeDockScreen)
    }

    @objc private func moveAllWindows(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? NSNumber,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber) == id
              }) else { return }
        DockBarWindowMover.moveAll(to: screen)
    }

    @objc private func setDockSize(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? Double { DockBarController.shared.setIconSize(CGFloat(v)) }
    }

    @objc private func toggleDockMinimized(_ sender: NSMenuItem) {
        DockBarController.shared.setMinimized(!DockBarController.shared.isMinimized)
    }

    @objc private func toggleWindowGuard(_ sender: NSMenuItem) {
        DockBarController.shared.setGuardsWindows(!DockBarController.shared.guardsWindows)
    }

    @objc private func toggleSystemDock(_ sender: NSMenuItem) {
        DockBarController.shared.setSystemDockHidden(!DockBarController.shared.isSystemDockHidden)
    }

    @objc private func quitAppWrapper() {
        quitApp()
    }

    @objc private func restartAppWrapper() {
        restartApp()
    }

    @objc private func checkForUpdatesWrapper() {
        updater.checkForUpdates()
    }

    @objc private func openDonationPage() {
        NSWorkspace.shared.open(Links.donate)
    }

    @objc private func openProPage() {
        DockDoorPro.open()
    }

    @objc private func openSourcePage() {
        NSWorkspace.shared.open(Links.repository)
    }

    private var wakeRecoveryTask: Task<Void, Never>?
    private var screenParametersDebounce: DispatchWorkItem?

    @objc private func handleScreenParametersChanged() {
        screenParametersDebounce?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.handleSystemWake() }
        screenParametersDebounce = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: workItem)
    }

    @objc private func handleSystemWake() {
        wakeRecoveryTask?.cancel()

        wakeRecoveryTask = Task {
            var delay: UInt64 = 1_000_000_000 // 1s
            var totalWaited: UInt64 = 0
            let maxWait: UInt64 = 15_000_000_000 // 15s

            while !Task.isCancelled, totalWaited < maxWait {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
                totalWaited += delay

                if isAccessibilityReady() {
                    DebugLogger.log("Wake recovery", details: "AX canary passed after \(totalWaited / 1_000_000)ms")
                    break
                }

                DebugLogger.log("Wake recovery", details: "AX canary failed after \(totalWaited / 1_000_000)ms, backing off")
                delay = min(delay * 2, maxWait - totalWaited)
            }

            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                self?.recoverObserversAndTaps()
            }
        }
    }

    func recoverObserversAndTaps() {
        dockObserver?.reset()
        keybindHelper?.recover()
        appClosureObserver?.reset()
        dockLocker?.reset()
        windowGestureController?.reset()
    }

    @objc func openSettingsWindow(_ sender: Any?) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        settingsManager?.showSettings()
    }

    func closeSettingsWindow() {
        settingsManager?.close()
    }

    func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    func restartApp() {
        Process.launchedProcess(launchPath: "/usr/bin/open", arguments: ["-n", Bundle.main.bundlePath])
        quitApp()
    }

    private func handleFirstTimeLaunch() {
        let currentMouseLocation = CGEvent(source: nil)?.location ?? .zero
        let screen = NSScreen.screenFromQuartzPoint(currentMouseLocation)

        if !animationsEnabled {
            showOnboardingWindow(on: screen)
            return
        }

        let overlay = CinematicOverlay(screen: screen) { [weak self] in
            self?.cinematicOverlay = nil
            self?.showOnboardingWindow(on: screen)
        }
        cinematicOverlay = overlay
        overlay.orderFront(nil)
        overlay.fadeIn()
    }

    private func showOnboardingWindow(on screen: NSScreen) {
        let newWindow = SwiftUIWindow(
            styleMask: [.titled, .closable, .fullSizeContentView],
            content: {
                FirstTimeView()
            }
        )
        newWindow.isReleasedWhenClosed = false

        let customToolbar = NSToolbar()
        customToolbar.showsBaselineSeparator = false
        newWindow.titlebarAppearsTransparent = true
        newWindow.titleVisibility = .hidden
        newWindow.toolbarStyle = .unified
        newWindow.styleMask.insert(.titled)
        newWindow.toolbar = customToolbar
        newWindow.isOpaque = false

        newWindow.standardWindowButton(.closeButton)?.isHidden = false
        newWindow.standardWindowButton(.miniaturizeButton)?.isHidden = true
        newWindow.standardWindowButton(.zoomButton)?.isHidden = true

        newWindow.level = SystemPreferencesHelper.requiresManualGrant ? .normal : .floating

        let screenFrame = screen.visibleFrame
        let windowOrigin = NSPoint(
            x: screenFrame.midX - newWindow.frame.width / 2,
            y: screenFrame.midY - newWindow.frame.height / 2
        )

        newWindow.setFrameOrigin(windowOrigin)
        newWindow.isMovableByWindowBackground = true
        onboardingWindow = newWindow

        newWindow.alphaValue = 0
        newWindow.show()
        newWindow.makeKeyAndOrderFront(nil)
        newWindow.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            newWindow.animator().alphaValue = 1
        }
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window == onboardingWindow {
            onboardingWindow = nil
        }
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleDockBar(_:)):
            menuItem.state = DockBarController.shared.isEnabled ? .on : .off
        case #selector(setDockSize(_:)):
            menuItem.state = (menuItem.representedObject as? Double) == Double(DockBarController.shared.iconSize) ? .on : .off
        case #selector(toggleDockMinimized(_:)):
            menuItem.state = DockBarController.shared.isMinimized ? .on : .off
        case #selector(toggleWindowGuard(_:)):
            menuItem.state = DockBarController.shared.guardsWindows ? .on : .off
        case #selector(toggleSystemDock(_:)):
            menuItem.state = DockBarController.shared.isSystemDockHidden ? .on : .off
        case #selector(toggleDockBarMainScreen(_:)):
            menuItem.state = DockBarController.shared.includeDockScreen ? .on : .off
        default: break
        }
        return true
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Move All Windows To" else { return }
        menu.removeAllItems()
        for (i, screen) in NSScreen.screens.enumerated() {
            let item = NSMenuItem(title: "\(i + 1). \(screen.localizedName)", action: #selector(moveAllWindows(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            menu.addItem(item)
        }
    }
}
