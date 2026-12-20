import AppKit
import Defaults
import SwiftUI
import UniformTypeIdentifiers

func dockBarLog(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    let path = "/tmp/dockx-bar.log"
    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}

// MARK: - Model

struct DockBarItem: Identifiable, Equatable {
    let id: String // bundle id, or path when there is no bundle id
    let name: String
    let url: URL?
    let isPinned: Bool
    var runningApp: NSRunningApplication?
    var isRunning: Bool { runningApp != nil }
    static func == (l: DockBarItem, r: DockBarItem) -> Bool {
        l.id == r.id && l.isRunning == r.isRunning && l.isPinned == r.isPinned
    }
}

/// One shared model so every monitor shows exactly the same dock.
final class DockBarModel: ObservableObject {
    @Published var items: [DockBarItem] = []
    @Published var frontmostID: String?
    private var observers: [NSObjectProtocol] = []

    init() {
        refresh()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification]
        {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        }
    }

    deinit { observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) } }

    private static let pinnedKey = "dockx.bar.pinned"

    private func macDockPinnedURLs() -> [URL] {
        guard let dock = UserDefaults(suiteName: "com.apple.dock"),
              let apps = dock.array(forKey: "persistent-apps") as? [[String: Any]] else { return [] }
        return apps.compactMap { entry in
            guard let tile = entry["tile-data"] as? [String: Any],
                  let file = tile["file-data"] as? [String: Any],
                  let s = file["_CFURLString"] as? String else { return nil }
            return URL(string: s) ?? URL(fileURLWithPath: s)
        }
    }

    /// DockX keeps its own pinned list. It starts as a copy of the macOS Dock's, then is yours to change.
    private func pinnedURLs() -> [URL] {
        if let saved = UserDefaults.standard.array(forKey: Self.pinnedKey) as? [String] {
            return saved.compactMap { URL(string: $0) }
        }
        let seed = macDockPinnedURLs()
        UserDefaults.standard.set(seed.map(\.absoluteString), forKey: Self.pinnedKey)
        return seed
    }

    private func savePinned(_ urls: [URL]) {
        UserDefaults.standard.set(urls.map(\.absoluteString), forKey: Self.pinnedKey)
        refresh()
    }

    private func sameApp(_ a: URL, _ b: URL) -> Bool {
        if let x = Bundle(url: a)?.bundleIdentifier, let y = Bundle(url: b)?.bundleIdentifier { return x == y }
        return a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    /// Pins an app at `index` of the pinned list; an app that is already pinned is moved there instead.
    func pin(_ url: URL, at index: Int) {
        var list = pinnedURLs()
        var target = index
        if let existing = list.firstIndex(where: { sameApp($0, url) }) {
            list.remove(at: existing)
            if existing < target { target -= 1 }
        }
        list.insert(url, at: max(0, min(target, list.count)))
        savePinned(list)
    }

    func unpin(_ url: URL) {
        savePinned(pinnedURLs().filter { !sameApp($0, url) })
    }

    func refresh() {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        var byBundle: [String: NSRunningApplication] = [:]
        // Several processes can share one bundle id (profile launchers, automation instances);
        // the oldest one is the app the user actually started.
        for app in running {
            guard let b = app.bundleIdentifier else { continue }
            if let existing = byBundle[b], (existing.launchDate ?? .distantFuture) <= (app.launchDate ?? .distantFuture) { continue }
            byBundle[b] = app
        }

        var result: [DockBarItem] = []
        var seen = Set<String>()
        for url in pinnedURLs() {
            let bundle = Bundle(url: url)
            let id = bundle?.bundleIdentifier ?? url.path
            guard seen.insert(id).inserted else { continue }
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            result.append(DockBarItem(id: id, name: name, url: url, isPinned: true, runningApp: byBundle[id]))
        }
        for app in running {
            let id = app.bundleIdentifier ?? app.executableURL?.path ?? "\(app.processIdentifier)"
            guard seen.insert(id).inserted else { continue }
            result.append(DockBarItem(id: id, name: app.localizedName ?? id, url: app.bundleURL, isPinned: false, runningApp: app))
        }
        items = result
        frontmostID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    func activate(_ item: DockBarItem) {
        if let app = item.runningApp {
            app.unhide()
            if let url = app.bundleURL ?? item.url {
                // Same as a Dock click: brings windows forward and asks the app to reopen if it has none.
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: config)
            } else {
                app.activate(options: [.activateAllWindows])
            }
        } else if let url = item.url {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

// MARK: - View

struct DockBarView: View {
    @ObservedObject var model: DockBarModel
    var iconSize: CGFloat
    /// Reports each icon's frame (panel content coordinates, top-left origin).
    var onFrame: (DockBarItem, CGRect) -> Void = { _, _ in }
    var minimized: Bool = false
    var onToggleMinimize: () -> Void = {}
    /// Apps dropped on the bar, with the drop x position in panel coordinates.
    var onDropApps: ([URL], CGFloat) -> Void = { _, _ in }
    @State private var dropTargeted = false

    var body: some View {
        if minimized {
            // Small handle: click to bring the dock back.
            Button(action: onToggleMinimize) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 56, height: 16)
                    .background(Capsule().fill(.ultraThinMaterial).overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1)))
            }
            .buttonStyle(.plain)
            .help("Show dock")
            .fixedSize()
        } else {
            fullBar
        }
    }

    private var fullBar: some View {
        HStack(spacing: 8) {
            ForEach(model.items) { item in
                DockBarIcon(item: item, size: iconSize, isFront: model.frontmostID == item.id, model: model, onFrame: onFrame)
            }
            Divider().frame(height: iconSize * 0.7).opacity(0.4)
            Button(action: onToggleMinimize) {
                Image(systemName: "chevron.down.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help("Minimize dock")
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers, location in
            var urls: [URL] = []
            let group = DispatchGroup()
            for provider in providers {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
                    else if let url = item as? URL { urls.append(url) }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let apps = urls.filter { $0.pathExtension.lowercased() == "app" }
                if !apps.isEmpty { onDropApps(apps, location.x) }
            }
            return true
        }
        .overlay(alignment: .leading) {
            if dropTargeted { Capsule().fill(Color.accentColor.opacity(0.8)).frame(width: 3, height: iconSize).padding(.leading, 3) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        )
        .fixedSize()
    }
}

struct DockBarIcon: View {
    let item: DockBarItem
    let size: CGFloat
    let isFront: Bool
    let model: DockBarModel
    var onFrame: (DockBarItem, CGRect) -> Void
    @State private var hovering = false

    private var icon: NSImage {
        if let url = item.url { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
    }

    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: size, height: size)
                .scaleEffect(hovering ? 1.25 : 1.0, anchor: .bottom)
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hovering)
            Circle()
                .fill(Color.white.opacity(item.isRunning ? (isFront ? 1 : 0.6) : 0))
                .frame(width: 4, height: 4)
        }
        .contentShape(Rectangle())
        .background(GeometryReader { g in
            Color.clear
                .onAppear { onFrame(item, g.frame(in: .global)) }
                .onChange(of: g.frame(in: .global)) { onFrame(item, $0) }
        })
        .onHover { hovering = $0 }
        .onTapGesture { model.activate(item) }
        .onDrag { // drag a pinned icon within the bar to reorder it
            if let url = item.url { return NSItemProvider(object: url as NSURL) }
            return NSItemProvider()
        }
        .help(item.name)
        .contextMenu {
            Button(item.isRunning ? "Show" : "Open") { model.activate(item) }
            if let url = item.url {
                if item.isPinned {
                    Button("Remove from Dock") { model.unpin(url) }
                } else {
                    Button("Keep in Dock") { model.pin(url, at: Int.max) }
                }
            }
            if let app = item.runningApp {
                Button(app.isHidden ? "Unhide" : "Hide") { if app.isHidden { app.unhide() } else { app.hide() } }
                Button("Quit") { app.terminate() }
            }
            let profiles = ChromiumProfiles.profiles(for: item.id)
            if !profiles.isEmpty {
                Divider()
                Menu("Open Profile") {
                    ForEach(profiles) { profile in
                        Button(profile.name) {
                            ChromiumProfiles.open(profile, of: item.runningApp, bundleURL: item.url, profileCount: profiles.count)
                        }
                    }
                }
            }
            if let url = item.url { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
        }
    }
}

// MARK: - Panels (one per monitor)

final class DockBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Creates and keeps one identical dock bar on every connected monitor.
final class DockBarController {
    static let shared = DockBarController()

    static let enabledKey = "dockx.bar.enabled"
    static let includeDockScreenKey = "dockx.bar.includeDockScreen"
    static let iconSizeKey = "dockx.bar.iconSize"

    private let model = DockBarModel()
    private let windowGuard = DockBarWindowGuard()
    static let guardWindowsKey = "dockx.bar.guardWindows"
    var guardsWindows: Bool { UserDefaults.standard.object(forKey: Self.guardWindowsKey) as? Bool ?? true }
    /// Resizes every bar on every monitor at once.
    func setIconSize(_ size: CGFloat) {
        UserDefaults.standard.set(Double(size), forKey: Self.iconSizeKey)
        reposition()
    }

    func setGuardsWindows(_ on: Bool) { UserDefaults.standard.set(on, forKey: Self.guardWindowsKey) }

    /// Each visible bar plus a little clearance, in global top-left coordinates.
    private func keepOutRects() -> [CGRect] {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return panels.values.filter(\.isVisible).map { p in
            let f = p.frame
            return CGRect(x: f.minX - 6, y: primaryTop - f.maxY - 6, width: f.width + 12, height: f.height + 6 + 8 + 1000)
        }
    }

    private var panels: [CGDirectDisplayID: DockBarPanel] = [:]
    private var started = false

    var isEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    var includeDockScreen: Bool { UserDefaults.standard.object(forKey: Self.includeDockScreenKey) as? Bool ?? true }
    var iconSize: CGFloat { CGFloat(UserDefaults.standard.object(forKey: Self.iconSizeKey) as? Double ?? 48) }

    func start() {
        guard !started else { return }
        started = true
        installMouseMonitors()
        if !CGPreflightScreenCaptureAccess() {
            // Registers DockX in Privacy > Screen & System Audio Recording and shows the system prompt.
            _ = CGRequestScreenCaptureAccess()
        }
        dockBarLog("startup: AX=\(AXIsProcessTrusted()) ScreenRecording=\(CGPreflightScreenCaptureAccess()) bundle=\(Bundle.main.bundleIdentifier ?? "?")")
        windowGuard.keepOutRects = { [weak self] in self?.keepOutRects() ?? [] }
        windowGuard.isEnabled = { [weak self] in self?.guardsWindows ?? false }
        windowGuard.start()
        startVisibilityTimer()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            // Displays often report several changes in a row; settle first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.rebuild() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reposition()
        }
        rebuild()
    }

    // MARK: Hide / show the macOS Dock

    private static let dockDomain = "com.apple.dock" as CFString
    private static let prevAutohideKey = "dockx.bar.prevAutohide"
    private static let prevDelayKey = "dockx.bar.prevAutohideDelay"

    private func dockValue(_ key: String) -> Any? {
        CFPreferencesAppSynchronize(Self.dockDomain)
        return CFPreferencesCopyAppValue(key as CFString, Self.dockDomain)
    }

    /// The macOS Dock counts as hidden when it auto-hides with a very long reveal delay.
    var isSystemDockHidden: Bool {
        let auto = (dockValue("autohide") as? Bool) ?? false
        let delay = (dockValue("autohide-delay") as? Double) ?? 0
        return auto && delay >= 100
    }

    private func runTool(_ path: String, _ args: [String]) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }

    func setSystemDockHidden(_ hide: Bool) {
        let defaults = UserDefaults.standard
        if hide {
            if !isSystemDockHidden {
                // Remember the user's own settings so unhiding restores them exactly.
                defaults.set((dockValue("autohide") as? Bool) ?? false, forKey: Self.prevAutohideKey)
                if let d = dockValue("autohide-delay") as? Double { defaults.set(d, forKey: Self.prevDelayKey) } else { defaults.removeObject(forKey: Self.prevDelayKey) }
            }
            runTool("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", "true"])
            runTool("/usr/bin/defaults", ["write", "com.apple.dock", "autohide-delay", "-float", "1000"])
        } else {
            let wasAutohide = defaults.object(forKey: Self.prevAutohideKey) as? Bool ?? false
            runTool("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", wasAutohide ? "true" : "false"])
            if let d = defaults.object(forKey: Self.prevDelayKey) as? Double {
                runTool("/usr/bin/defaults", ["write", "com.apple.dock", "autohide-delay", "-float", String(d)])
            } else {
                runTool("/usr/bin/defaults", ["delete", "com.apple.dock", "autohide-delay"])
            }
        }
        runTool("/usr/bin/killall", ["Dock"])
        // Give the Dock a moment to relaunch, then re-seat the bars against the new usable area.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.rebuild() }
    }

    func setEnabled(_ on: Bool) { UserDefaults.standard.set(on, forKey: Self.enabledKey); rebuild() }
    func setIncludeDockScreen(_ on: Bool) { UserDefaults.standard.set(on, forKey: Self.includeDockScreenKey); rebuild() }

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// True when the macOS Dock is currently taking space at the bottom of this screen.
    private func systemDockOccupiesBottom(of screen: NSScreen) -> Bool {
        screen.visibleFrame.minY - screen.frame.minY > 20
    }

    // MARK: Minimize + full-screen behaviour

    static let minimizedKey = "dockx.bar.minimized"
    private var visibilityTimer: Timer?
    /// Displays that are in a full-screen space right now.
    private var fullScreenNow = Set<CGDirectDisplayID>()
    /// Full-screen displays where the user expanded the bar (reset each time full screen starts or ends).
    private var expandedInFullScreen = Set<CGDirectDisplayID>()
    /// Minimized state each panel was last laid out with.
    private var appliedMinimized: [CGDirectDisplayID: Bool] = [:]

    var isMinimized: Bool { UserDefaults.standard.bool(forKey: Self.minimizedKey) }

    /// Full-screen displays start minimized (just the handle); elsewhere the saved setting applies.
    private func isMinimized(display id: CGDirectDisplayID) -> Bool {
        fullScreenNow.contains(id) ? !expandedInFullScreen.contains(id) : isMinimized
    }

    private func displayID(of panel: DockBarPanel) -> CGDirectDisplayID? {
        panels.first(where: { $0.value === panel })?.key
    }

    func setMinimized(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.minimizedKey)
        applyMinimizedStates()
    }

    /// Handle / button clicked on one monitor.
    private func toggleMinimized(on panel: DockBarPanel) {
        guard let id = displayID(of: panel) else { return }
        if fullScreenNow.contains(id) {
            if expandedInFullScreen.contains(id) { expandedInFullScreen.remove(id) } else { expandedInFullScreen.insert(id) }
            applyMinimizedStates()
        } else {
            setMinimized(!isMinimized)
        }
    }

    /// Re-lays out any panel whose minimized state changed.
    private func applyMinimizedStates() {
        var changed = false
        for (id, panel) in panels {
            let m = isMinimized(display: id)
            guard appliedMinimized[id] != m else { continue }
            appliedMinimized[id] = m
            iconFrames[ObjectIdentifier(panel)] = nil // old icon positions no longer apply
            if currentHover?.panel === panel { currentHover = nil }
            changed = true
        }
        if changed {
            SharedPreviewWindowCoordinator.activeInstance?.hideWindow()
            reposition()
        }
    }

    private func startVisibilityTimer() {
        guard visibilityTimer == nil else { return }
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.updateVisibility() }
        RunLoop.main.add(t, forMode: .common)
        visibilityTimer = t
    }

    /// Displays currently showing a window that covers the whole display (a full-screen space).
    private func fullScreenDisplays() -> Set<CGDirectDisplayID> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var result = Set<CGDirectDisplayID>()
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? pid_t) != me,
                  let bDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: bDict) else { continue }
            for id in panels.keys {
                let d = CGDisplayBounds(id)
                if abs(b.minX - d.minX) < 2, abs(b.minY - d.minY) < 2, abs(b.width - d.width) < 2, abs(b.height - d.height) < 2 { result.insert(id) }
            }
        }
        return result
    }

    private func updateVisibility() {
        let now = fullScreenDisplays()
        // Entering or leaving full screen on a display resets it to the default (minimized in full screen).
        for id in now.symmetricDifference(fullScreenNow) {
            expandedInFullScreen.remove(id)
        }
        fullScreenNow = now
        for panel in panels.values where !panel.isVisible {
            panel.orderFrontRegardless()
        }
        applyMinimizedStates()
    }

    private func rebuild() {
        let screens = isEnabled ? NSScreen.screens : []
        let wanted: [(CGDirectDisplayID, NSScreen)] = screens.compactMap { s in
            guard let id = displayID(s) else { return nil }
            if !includeDockScreen, systemDockOccupiesBottom(of: s) { return nil }
            return (id, s)
        }
        let wantedIDs = Set(wanted.map(\.0))
        for (id, panel) in panels where !wantedIDs.contains(id) {
            panel.orderOut(nil)
            panels[id] = nil
        }
        for (id, screen) in wanted {
            let panel = panels[id] ?? makePanel()
            panels[id] = panel
            place(panel, on: screen)
        }
        updateVisibility()
    }

    private func reposition() {
        for screen in NSScreen.screens {
            if let id = displayID(screen), let panel = panels[id] { place(panel, on: screen) }
        }
    }

    private func rootView(for panel: DockBarPanel) -> DockBarView {
        DockBarView(model: model, iconSize: iconSize, onFrame: { [weak self, weak panel] item, rect in
            guard let self, let panel else { return }
            iconFrames[ObjectIdentifier(panel), default: [:]][item.id] = (item, rect)
        }, minimized: displayID(of: panel).map { isMinimized(display: $0) } ?? isMinimized, onToggleMinimize: { [weak self, weak panel] in
            guard let self, let panel else { return }
            toggleMinimized(on: panel)
        }, onDropApps: { [weak self, weak panel] urls, x in
            guard let self, let panel else { return }
            // Insert before the first icon whose centre is right of the drop point.
            let frames = (iconFrames[ObjectIdentifier(panel)]?.values.map(\.rect) ?? []).sorted { $0.minX < $1.minX }
            var index = frames.filter { $0.midX < x }.count
            for url in urls {
                model.pin(url, at: index)
                index += 1
            }
        })
    }

    // Icon frames per panel (panel-local, top-left origin). Hover is detected from raw mouse
    // movement because SwiftUI's onHover is unreliable in non-activating panels of menu-bar apps.
    private var iconFrames: [ObjectIdentifier: [String: (item: DockBarItem, rect: CGRect)]] = [:]
    private var mouseMonitors: [Any] = []
    private var currentHover: (panel: DockBarPanel, item: DockBarItem)?

    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in self?.mouseMoved() }) { mouseMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] e in self?.mouseMoved(); return e }) { mouseMonitors.append(l) }
    }

    private func mouseMoved() {
        let p = NSEvent.mouseLocation
        var hit: (DockBarPanel, DockBarItem, CGRect)?
        for (id, panel) in panels where panel.isVisible && !isMinimized(display: id) && panel.frame.contains(p) {
            let local = CGPoint(x: p.x - panel.frame.minX, y: panel.frame.maxY - p.y) // top-left origin
            if let entry = iconFrames[ObjectIdentifier(panel)]?.values.first(where: { $0.rect.contains(local) }),
               model.items.contains(where: { $0.id == entry.item.id })
            {
                hit = (panel, entry.item, entry.rect)
            }
        }
        if let hit {
            if currentHover?.item.id == hit.1.id, currentHover?.panel === hit.0 { return }
            if let old = currentHover { hoverChanged(item: old.item, iconRect: .zero, hovering: false, panel: old.panel) }
            currentHover = (hit.0, hit.1)
            dockBarLog("hover enter \(hit.1.name)")
            hoverChanged(item: hit.1, iconRect: hit.2, hovering: true, panel: hit.0)
        } else if let old = currentHover {
            currentHover = nil
            dockBarLog("hover exit \(old.item.name)")
            hoverChanged(item: old.item, iconRect: .zero, hovering: false, panel: old.panel)
        }
    }

    // MARK: Window previews (reuses DockX's own preview engine)

    private var hoveredID: String?
    private var hideWorkItem: DispatchWorkItem?

    private func hoverChanged(item: DockBarItem, iconRect: CGRect, hovering: Bool, panel: DockBarPanel) {
        hideWorkItem?.cancel()
        if hovering {
            hoveredID = item.id
            showPreview(for: item, iconRect: iconRect, panel: panel)
        } else {
            if hoveredID == item.id { hoveredID = nil }
            let work = DispatchWorkItem { [weak self] in
                guard let self, hoveredID == nil,
                      let coordinator = SharedPreviewWindowCoordinator.activeInstance,
                      !coordinator.mouseIsWithinPreviewWindow else { return }
                coordinator.hideWindow()
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    private func showPreview(for item: DockBarItem, iconRect: CGRect, panel: DockBarPanel) {
        guard Defaults[.enableDockPreviews] else { dockBarLog("previews disabled in settings"); return }
        guard let app = item.runningApp else { dockBarLog("\(item.name) not running"); return }
        guard !WindowUtil.isAppFiltered(app) else { dockBarLog("\(item.name) filtered"); return }
        // SwiftUI .global frame is top-left based inside the panel; convert to AppKit screen coordinates.
        let screenRect = CGRect(x: panel.frame.minX + iconRect.minX,
                                y: panel.frame.maxY - iconRect.maxY,
                                width: iconRect.width, height: iconRect.height)
        let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens[0]
        Task { @MainActor [weak self] in
            guard let coordinator = SharedPreviewWindowCoordinator.activeInstance else { dockBarLog("no preview coordinator"); return }
            var windows: [WindowInfo] = []
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier ?? "")
                .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            for inst in instances.isEmpty ? [app] : instances {
                windows += await (try? WindowUtil.getActiveWindows(of: inst, context: .dockPreview)) ?? []
            }
            dockBarLog("\(item.name): \(windows.count) windows, AX=\(AXIsProcessTrusted()), SR=\(CGPreflightScreenCaptureAccess())")
            guard self?.hoveredID == item.id else { return } // mouse moved on while loading
            if windows.isEmpty {
                guard Defaults[.showWindowlessAppsInDockPreview] else { return }
                windows = [WindowInfo.windowlessEntry(for: app)]
            }
            coordinator.showWindow(
                appName: app.localizedName ?? item.name,
                windows: windows,
                mouseLocation: NSEvent.mouseLocation,
                mouseScreen: screen,
                dockItemElement: nil,
                overrideDelay: false,
                onWindowTap: nil,
                bundleIdentifier: app.bundleIdentifier,
                bypassDockMouseValidation: true,
                dockPositionOverride: .cli,
                dockItemFrameOverride: screenRect
            )
            dockBarLog("showWindow called for \(item.name) at \(screenRect)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                dockBarLog("after 1s: visible=\(coordinator.isVisible) frame=\(coordinator.frame) level=\(coordinator.level.rawValue)")
            }
        }
    }

    private func makePanel() -> DockBarPanel {
        let panel = DockBarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let hosting = NSHostingView(rootView: rootView(for: panel))
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        return panel
    }

    private func place(_ panel: DockBarPanel, on screen: NSScreen) {
        guard let hosting = panel.contentView as? NSHostingView<DockBarView> else { return }
        hosting.rootView = rootView(for: panel)
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        // Sit just above whatever already occupies the bottom (the macOS Dock, if shown here).
        let bottom = max(screen.visibleFrame.minY, screen.frame.minY) + 8
        let x = screen.frame.midX - size.width / 2
        panel.setFrame(NSRect(x: x, y: bottom, width: size.width, height: size.height), display: true)
    }
}

// MARK: - Window guard (windows never overlap the bars)

/// Watches on-screen windows and pulls back any that reach into a bar, e.g. after a titlebar
/// double-click "zoom". Skipped while a mouse button is down so it never fights a drag or resize.
final class DockBarWindowGuard {
    private var timer: Timer?
    /// Returns the keep-out rectangles (global, top-left origin, same space as AX/CG) of all visible bars.
    var keepOutRects: () -> [CGRect] = { [] }
    var isEnabled: () -> Bool = { true }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard isEnabled(), NSEvent.pressedMouseButtons & 1 == 0 else { return }
        let rects = keepOutRects()
        guard !rects.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let bDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bDict),
                  bounds.width >= 200, bounds.height >= 100 else { continue }
            for r in rects where bounds.maxY > r.minY + 1 && bounds.minY < r.maxY && bounds.maxX > r.minX && bounds.minX < r.maxX {
                fix(pid: pid, bounds: bounds, keepOut: r)
                break
            }
        }
    }

    private func axPoint(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    private func axSize(_ el: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success, let v else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &sz) ? sz : nil
    }

    private func fix(pid: pid_t, bounds: CGRect, keepOut: CGRect) {
        let app = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return }
        for win in wins {
            guard let pos = axPoint(win, kAXPositionAttribute), let size = axSize(win),
                  abs(pos.x - bounds.minX) < 3, abs(pos.y - bounds.minY) < 3,
                  abs(size.width - bounds.width) < 3, abs(size.height - bounds.height) < 3 else { continue }
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &ref) == .success, (ref as? Bool) == true { return }
            if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &ref) == .success,
               let sub = ref as? String, sub != kAXStandardWindowSubrole as String, sub != kAXDialogSubrole as String { return }

            let screenTop: CGFloat = 30 // keep clear of the menu bar
            var newH = keepOut.minY - pos.y
            var newY = pos.y
            if newH < 160 { // window starts too low to simply shrink: lift it instead
                newY = max(screenTop, keepOut.minY - size.height)
                newH = keepOut.minY - newY
            }
            var settable = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &settable)
            if newY != pos.y {
                var p = CGPoint(x: pos.x, y: newY)
                if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, v) }
            }
            if settable.boolValue, newH < size.height {
                var s = CGSize(width: size.width, height: newH)
                if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v) }
            }
            dockBarLog("guard: adjusted a window of pid \(pid) to clear the bar")
            return
        }
    }
}

// MARK: - Move every window to one monitor

enum DockBarWindowMover {
    /// Moves all normal windows to `target`, keeping each window's relative position and size
    /// (so a maximized window stays maximized on the new screen).
    static func moveAll(to target: NSScreen) {
        let screens = NSScreen.screens
        let primaryTop = screens.first?.frame.maxY ?? 0
        func axRect(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: primaryTop - r.maxY, width: r.width, height: r.height) }
        let targetFull = axRect(target.frame)
        let targetVis = axRect(target.visibleFrame)
        let sources: [(frame: CGRect, vis: CGRect)] = screens.map { (axRect($0.frame), axRect($0.visibleFrame)) }
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != me }

        DispatchQueue.global(qos: .userInitiated).async {
            func point(_ el: AXUIElement, _ a: String) -> CGPoint? {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success, let v else { return nil }
                var p = CGPoint.zero
                return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
            }
            func size(_ el: AXUIElement) -> CGSize? {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success, let v else { return nil }
                var z = CGSize.zero
                return AXValueGetValue(v as! AXValue, .cgSize, &z) ? z : nil
            }
            func setPos(_ el: AXUIElement, _ p: CGPoint) { var p = p; if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v) } }
            func setSize(_ el: AXUIElement, _ z: CGSize) { var z = z; if let v = AXValueCreate(.cgSize, &z) { AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v) } }

            var moved = 0
            for app in apps {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
                      let wins = ref as? [AXUIElement] else { continue }
                for win in wins {
                    var v: CFTypeRef?
                    if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &v) == .success, (v as? Bool) == true { continue }
                    if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &v) == .success, (v as? Bool) == true { continue }
                    if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &v) == .success,
                       let sub = v as? String, sub != kAXStandardWindowSubrole as String, sub != kAXDialogSubrole as String { continue }
                    guard let pos = point(win, kAXPositionAttribute), let sz = size(win), sz.width > 50, sz.height > 50 else { continue }

                    let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
                    let src = sources.first(where: { $0.frame.contains(center) }) ?? sources[0]
                    if src.frame == targetFull { continue } // already on the target monitor

                    let relX = (pos.x - src.vis.minX) / src.vis.width
                    let relY = (pos.y - src.vis.minY) / src.vis.height
                    let newW = min(max(sz.width / src.vis.width * targetVis.width, 300), targetVis.width)
                    let newH = min(max(sz.height / src.vis.height * targetVis.height, 200), targetVis.height)
                    let newX = min(max(targetVis.minX + relX * targetVis.width, targetVis.minX), targetVis.maxX - newW)
                    let newY = min(max(targetVis.minY + relY * targetVis.height, targetVis.minY), targetVis.maxY - newH)

                    setSize(win, CGSize(width: newW, height: newH)) // resize first so it fits the new screen
                    setPos(win, CGPoint(x: newX, y: newY))
                    setSize(win, CGSize(width: newW, height: newH)) // some apps clamp the first resize
                    moved += 1
                }
            }
            dockBarLog("moveAll: moved \(moved) windows to \(target.localizedName)")
        }
    }
}

// MARK: - Settings

struct DockBarSettingsSection: View {
    @AppStorage(DockBarController.iconSizeKey) private var iconSize: Double = 48

    var body: some View {
        SettingsSliderRow(title: "Dock bar icon size", value: $iconSize, range: 28 ... 96, defaultValue: 48, unit: " pt", step: 1)
            .settingsSearchTarget("general.dockBarSize")
            .settingsAnnotation("Resizes the DockX bar on every monitor.")
            .onChange(of: iconSize) { DockBarController.shared.setIconSize(CGFloat($0)) }
    }
}

// MARK: - Chromium browser profiles (Chrome, Edge, Brave)

struct ChromiumProfile: Identifiable {
    let id: String // profile directory, e.g. "Profile 1"
    let name: String // name shown in the browser
}

enum ChromiumProfiles {
    private static let supportFolders: [String: String] = [
        "com.google.Chrome": "Google/Chrome",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.brave.Browser": "BraveSoftware/Brave-Browser",
    ]

    /// Profiles of a Chromium browser, read from its own "Local State" file. Empty for other apps.
    static func profiles(for bundleID: String) -> [ChromiumProfile] {
        guard let folder = supportFolders[bundleID] else { return [] }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(folder)/Local State")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [] }
        func order(_ dir: String) -> Int { dir == "Default" ? 0 : (Int(dir.replacingOccurrences(of: "Profile ", with: "")) ?? 999) }
        return cache.compactMap { dir, value in
            guard let name = (value as? [String: Any])?["name"] as? String else { return nil }
            return ChromiumProfile(id: dir, name: name)
        }.sorted { order($0.id) < order($1.id) }
    }

    /// Browser window titles end with the profile name when several profiles exist:
    /// "Page - Google Chrome - Name" (Chrome) or "Page - Name - Microsoft Edge" (Edge).
    private static func title(_ title: String, belongsTo profile: ChromiumProfile) -> Bool {
        title.hasSuffix(" - \(profile.name)") || title.contains(" - \(profile.name) - ")
    }

    /// Switches to the profile's window if one is open; otherwise opens the profile fresh.
    static func open(_ profile: ChromiumProfile, of app: NSRunningApplication?, bundleURL: URL?, profileCount: Int) {
        if let app, raiseWindow(of: profile, in: app, onlyProfile: profileCount <= 1) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if let url = app.bundleURL { NSWorkspace.shared.openApplication(at: url, configuration: config) }
            return
        }
        guard let url = app?.bundleURL ?? bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true // hands the request to the running browser, which opens the profile
        config.arguments = ["--profile-directory=\(profile.id)"]
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    private static func raiseWindow(of profile: ChromiumProfile, in app: NSRunningApplication, onlyProfile: Bool) -> Bool {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
              let wins = ref as? [AXUIElement] else { return false }
        for win in wins {
            var t: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &t) == .success, let name = t as? String else { continue }
            guard onlyProfile || title(name, belongsTo: profile) else { continue }
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            return true
        }
        return false
    }
}
