import AppKit
import ApplicationServices
import Darwin

/// Not public API, but every window switcher on macOS uses it: the CGWindowID behind an
/// Accessibility window element. It ties what the window server lists to what we can raise.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// One entry in the switcher.
struct SwitcherWindow: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String?
    let title: String
    let icon: NSImage?
    /// Nil for windows on other Spaces, which Accessibility can't see.
    let element: AXUIElement?
    var isMinimized: Bool
    var isHiddenApp: Bool
    var isFullScreen = false
    /// The Dock's red badge for the app ("3"), if it has one.
    var badge: String?
    /// The display the window is on, only when there's more than one.
    var displayName: String?
    /// How many windows the app has in the switcher.
    var windowCount = 1
    var memoryBytes: UInt64?
    /// The file the window shows, if the app says (`~/Documents/notes.txt`).
    var documentPath: String?

    var label: String { title.isEmpty ? appName : title }
}

/// The Accessibility side of listing and raising windows.
@MainActor
enum AXWindows {
    /// The app's windows Accessibility can see (this Space, plus minimized ones), by window ID.
    static func elements(pid: pid_t) -> [CGWindowID: AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        // A hung app shouldn't stall the switcher.
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let list = AXWindow.copyAttribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return [:] }
        var result: [CGWindowID: AXUIElement] = [:]
        for element in list {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(element, &id) == .success, id != 0 { result[id] = element }
        }
        return result
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        AXWindow.copyAttribute(element, attribute) as? String
    }

    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool {
        AXWindow.copyAttribute(element, attribute) as? Bool ?? false
    }
}

/// What the Dock shows on app icons (the red badge counts), read through Accessibility.
@MainActor
enum DockBadges {
    /// Badge text by app name.
    static func labels() -> [String: String] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return [:] }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        var labels: [String: String] = [:]
        for list in AXWindow.copyAttribute(root, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            for item in AXWindow.copyAttribute(list, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let title = AXWindows.string(item, kAXTitleAttribute),
                   let label = AXWindows.string(item, "AXStatusLabel"), !label.isEmpty {
                    labels[title] = label
                }
            }
        }
        return labels
    }
}

/// Remembers which apps you used most recently. The window server only knows stacking order for
/// windows on screen, so this is what puts an app on another Space or a minimized window in its
/// place in the list.
@MainActor
final class ActivationTracker {
    static let shared = ActivationTracker()

    /// Process IDs, most recently active first.
    private var order: [pid_t] = []
    private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        // Before we've seen any activation, the on-screen stacking order is the best guess.
        for pid in Self.onScreenPIDsFrontToBack() where !order.contains(pid) { order.append(pid) }
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier { touch(front) }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if let pid = app?.processIdentifier { self?.touch(pid) } }
        }
    }

    private func touch(_ pid: pid_t) {
        order.removeAll { $0 == pid }
        order.insert(pid, at: 0)
    }

    /// 0 is the most recent. Apps never seen go last.
    func rank(of pid: pid_t) -> Int { order.firstIndex(of: pid) ?? Int.max }

    private static func onScreenPIDsFrontToBack() -> [pid_t] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        var pids: [pid_t] = []
        for entry in info where (entry[kCGWindowLayer as String] as? Int) == 0 {
            if let pid = entry[kCGWindowOwnerPID as String] as? pid_t, !pids.contains(pid) { pids.append(pid) }
        }
        return pids
    }
}

/// Lists the windows the switcher offers, most recently used first.
@MainActor
enum WindowCatalog {
    private struct Candidate {
        let id: CGWindowID
        let pid: pid_t
        let cgTitle: String
        let bounds: CGRect
        let onScreen: Bool
    }

    private static let standardSubroles: Set<String> = ["AXStandardWindow", "AXDialog", "AXSystemDialog"]

    /// `onlyPID` limits the list to one app (the "windows of the current app" trigger).
    static func windows(settings: SwitcherSettings, onlyPID: pid_t?) -> [SwitcherWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }

        let me = ProcessInfo.processInfo.processIdentifier
        let excluded = Set(settings.excludedApps)
        var apps: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier, excluded.contains(id) { continue }
            apps[app.processIdentifier] = app
        }

        var candidates: [Candidate] = []
        for entry in info {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  onlyPID == nil || pid == onlyPID,
                  apps[pid] != nil,
                  let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 60, bounds.height >= 40 else { continue }
            candidates.append(Candidate(
                id: id, pid: pid,
                cgTitle: entry[kCGWindowName as String] as? String ?? "",
                bounds: bounds,
                onScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false
            ))
        }

        var axByPID: [pid_t: [CGWindowID: AXUIElement]] = [:]
        for pid in Set(candidates.map(\.pid)) { axByPID[pid] = AXWindows.elements(pid: pid) }

        let pointerArea = settings.scope == .pointerDisplay ? Self.pointerDisplayArea() : nil
        let badges = settings.showBadges ? DockBadges.labels() : [:]
        let displays = settings.showDisplayName && NSScreen.screens.count > 1 ? Self.displayAreas() : []
        var memory: [pid_t: UInt64] = [:]

        var visible: [SwitcherWindow] = []
        var others: [SwitcherWindow] = []
        for c in candidates {
            guard let app = apps[c.pid] else { continue }
            let element = axByPID[c.pid]?[c.id]
            let subrole = element.flatMap { AXWindows.string($0, kAXSubroleAttribute) }
            // Without Screen Recording, other apps' window names are hidden from the window
            // server, but Accessibility still has them.
            let axTitle = element.flatMap { AXWindows.string($0, kAXTitleAttribute) } ?? ""
            let title = axTitle.isEmpty ? c.cgTitle : axTitle
            let minimized = element.map { AXWindows.bool($0, kAXMinimizedAttribute) } ?? false
            let hiddenApp = app.isHidden

            if c.onScreen {
                // Palettes, popovers and other helper windows aren't worth switching to.
                if let subrole, !standardSubroles.contains(subrole) { continue }
                if let pointerArea, !pointerArea.contains(CGPoint(x: c.bounds.midX, y: c.bounds.midY)) { continue }
            } else if minimized || hiddenApp {
                guard settings.includeMinimized, element != nil || !title.isEmpty else { continue }
                if let subrole, !standardSubroles.contains(subrole) { continue }
            } else {
                // Off screen, not minimized, not hidden: on another Space.
                guard settings.includeOtherSpaces, !title.isEmpty,
                      c.bounds.width >= 200, c.bounds.height >= 120 else { continue }
                if let subrole, !standardSubroles.contains(subrole) { continue }
            }

            var window = SwitcherWindow(
                id: c.id, pid: c.pid, appName: app.localizedName ?? "App", bundleID: app.bundleIdentifier,
                title: title, icon: app.icon, element: element,
                isMinimized: minimized, isHiddenApp: hiddenApp && !c.onScreen
            )
            if settings.showStateIcons, let element { window.isFullScreen = AXWindows.bool(element, "AXFullScreen") }
            window.badge = badges[window.appName]
            window.displayName = displays.first {
                $0.area.contains(CGPoint(x: c.bounds.midX, y: c.bounds.midY))
            }?.name
            if settings.showMemory {
                if memory[c.pid] == nil, let bytes = Self.residentBytes(pid: c.pid) { memory[c.pid] = bytes }
                window.memoryBytes = memory[c.pid]
            }
            if settings.showDocumentPath, let element,
               let document = AXWindows.string(element, kAXDocumentAttribute),
               let path = URL(string: document)?.path, !path.isEmpty {
                window.documentPath = (path as NSString).abbreviatingWithTildeInPath
            }
            if c.onScreen { visible.append(window) } else { others.append(window) }
        }

        // Most recently used app first. Within an app, windows on screen come in stacking order
        // (the one you were in first), then minimized, hidden and other-Space windows.
        let stacking = Self.stackingOrder()
        let tracker = ActivationTracker.shared
        var result = (visible + others).enumerated().sorted { a, b in
            let (ra, rb) = (tracker.rank(of: a.element.pid), tracker.rank(of: b.element.pid))
            if ra != rb { return ra < rb }
            let (za, zb) = (stacking[a.element.id] ?? Int.max, stacking[b.element.id] ?? Int.max)
            if za != zb { return za < zb }
            return a.offset < b.offset
        }.map(\.element)
        var counts: [pid_t: Int] = [:]
        for window in result { counts[window.pid, default: 0] += 1 }
        for index in result.indices { result[index].windowCount = counts[result[index].pid] ?? 1 }
        return result
    }

    /// Position of each on-screen window from the front (0) to the back.
    private static func stackingOrder() -> [CGWindowID: Int] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [:] }
        var order: [CGWindowID: Int] = [:]
        for (index, entry) in info.enumerated() {
            if let id = entry[kCGWindowNumber as String] as? CGWindowID { order[id] = index }
        }
        return order
    }

    /// The main process's resident memory. Apps with helper processes (browsers) use more than this.
    private static func residentBytes(pid: pid_t) -> UInt64? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return info.pti_resident_size
    }

    /// Every display's name and area, in Accessibility's coordinates (origin top-left of the main display).
    private static func displayAreas() -> [(name: String, area: CGRect)] {
        guard let mainHeight = NSScreen.screens.first?.frame.height else { return [] }
        return NSScreen.screens.map { screen in
            let f = screen.frame
            return (screen.localizedName, CGRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height))
        }
    }

    private static func pointerDisplayArea() -> CGRect? {
        guard let mainHeight = NSScreen.screens.first?.frame.height,
              let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
        else { return nil }
        let f = screen.frame
        return CGRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height)
    }
}

/// Things you can do to a window from the switcher.
enum TileAction {
    case close, minimize, quitApp, hideApp
}

/// Brings a window to the front, or closes, minimizes or quits it.
@MainActor
enum WindowActivator {
    static func activate(_ window: SwitcherWindow) {
        guard let app = NSRunningApplication(processIdentifier: window.pid) else { return }
        if app.isHidden { app.unhide() }
        let axApp = AXUIElementCreateApplication(window.pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

        let element = window.element ?? AXWindows.elements(pid: window.pid)[window.id]
        guard let element else {
            // A window on another Space: Accessibility can't reach it, but activating its app
            // makes macOS switch to the Space it's on.
            app.activate(options: [.activateAllWindows])
            return
        }
        if window.isMinimized {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, element)
    }

    /// Whether `action` can be done to this window. Closing and minimizing need Accessibility to
    /// see the window, so they're out for windows on other Spaces.
    static func canPerform(_ action: TileAction, on window: SwitcherWindow) -> Bool {
        switch action {
        case .close: window.element != nil
        case .minimize: window.element != nil && !window.isMinimized
        case .quitApp, .hideApp: true
        }
    }

    /// Presses the window's close button, like clicking the red dot. Apps may still ask first
    /// ("Save changes?").
    @discardableResult
    static func close(_ window: SwitcherWindow) -> Bool {
        guard let element = window.element,
              let button = AXWindow.copyAttribute(element, kAXCloseButtonAttribute) else { return false }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    }

    @discardableResult
    static func minimize(_ window: SwitcherWindow) -> Bool {
        guard let element = window.element else { return false }
        return AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    @discardableResult
    static func quit(_ window: SwitcherWindow) -> Bool {
        NSRunningApplication(processIdentifier: window.pid)?.terminate() ?? false
    }

    @discardableResult
    static func hide(_ window: SwitcherWindow) -> Bool {
        NSRunningApplication(processIdentifier: window.pid)?.hide() ?? false
    }
}
