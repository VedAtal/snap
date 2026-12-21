import AppKit
import ApplicationServices

/// Private API: the CGWindowID behind an Accessibility window element.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

struct SwitcherWindow: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let label: String
    let icon: NSImage?
    /// Nil for windows on other Spaces, which Accessibility can't see.
    let element: AXUIElement?
    let isMinimized: Bool
}

extension AXWindow {
    /// The app's windows Accessibility can see (this Space, plus minimized ones), by window ID.
    static func elements(pid: pid_t) -> [CGWindowID: AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        // A hung app shouldn't stall the switcher.
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let list = copyAttribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return [:] }
        var result: [CGWindowID: AXUIElement] = [:]
        for element in list {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(element, &id) == .success, id != 0 { result[id] = element }
        }
        return result
    }
}

/// The window server only knows the stacking order of windows on screen, so app recency orders
/// the rest.
@MainActor
final class ActivationTracker {
    static let shared = ActivationTracker()

    /// Process IDs, most recently active first.
    private var order: [pid_t] = []
    private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        // Before we've seen any activation, the on-screen stacking order is the best guess.
        for pid in WindowCatalog.stackingOrder().map(\.pid) where !order.contains(pid) { order.append(pid) }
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

    /// Apps never seen go last.
    func rank(of pid: pid_t) -> Int { order.firstIndex(of: pid) ?? Int.max }
}

/// Lists the windows the switcher offers, most recently used first.
@MainActor
enum WindowCatalog {
    private static let standardSubroles: Set<String> = ["AXStandardWindow", "AXDialog", "AXSystemDialog"]

    /// `onlyPID` limits the list to one app.
    static func windows(excluding excludedApps: [String], onlyPID: pid_t?) -> [SwitcherWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }

        var apps: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && !excludedApps.contains(app.bundleIdentifier ?? "") {
            apps[app.processIdentifier] = app
        }

        var axByPID: [pid_t: [CGWindowID: AXUIElement]] = [:]
        var windows: [SwitcherWindow] = []
        for entry in info {
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  onlyPID == nil || pid == onlyPID,
                  let app = apps[pid],
                  let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 60, bounds.height >= 40 else { continue }

            if axByPID[pid] == nil { axByPID[pid] = AXWindow.elements(pid: pid) }
            let element = axByPID[pid]?[id]
            // Palettes, popovers and other helper windows aren't worth switching to.
            if let subrole = element.flatMap({ AXWindow.string($0, kAXSubroleAttribute) }),
               !standardSubroles.contains(subrole) { continue }
            // Without Screen Recording, other apps' window names are hidden from the window
            // server, but Accessibility still has them.
            let axTitle = element.flatMap { AXWindow.string($0, kAXTitleAttribute) } ?? ""
            let title = axTitle.isEmpty ? entry[kCGWindowName as String] as? String ?? "" : axTitle
            let minimized = element.map { AXWindow.bool($0, kAXMinimizedAttribute) } ?? false

            if entry[kCGWindowIsOnscreen as String] as? Bool ?? false {
                // Accessibility lists every real window on this Space, so one it doesn't is an app's
                // helper, unless the app lists none at all and the window has a title.
                if element == nil, axByPID[pid]?.isEmpty == false || title.isEmpty { continue }
            } else if minimized || app.isHidden {
                guard element != nil || !title.isEmpty else { continue }
            } else {
                // Off screen, not minimized, not hidden: on another Space.
                guard !title.isEmpty, bounds.width >= 200, bounds.height >= 120 else { continue }
            }
            windows.append(SwitcherWindow(
                id: id, pid: pid, label: title.isEmpty ? app.localizedName ?? "" : title,
                icon: app.icon, element: element, isMinimized: minimized
            ))
        }

        // Most recently used app first. Within an app, windows on screen come in stacking order
        // (the one you were in first), then minimized, hidden and other-Space windows.
        var stacking: [CGWindowID: Int] = [:]
        for (index, window) in stackingOrder().enumerated() { stacking[window.id] = index }
        let tracker = ActivationTracker.shared
        return windows.enumerated().sorted { a, b in
            let (ra, rb) = (tracker.rank(of: a.element.pid), tracker.rank(of: b.element.pid))
            if ra != rb { return ra < rb }
            let (za, zb) = (stacking[a.element.id] ?? Int.max, stacking[b.element.id] ?? Int.max)
            if za != zb { return za < zb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Normal windows on screen, front to back.
    static func stackingOrder() -> [(id: CGWindowID, pid: pid_t)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return info.compactMap { entry in
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return (id, pid)
        }
    }
}

extension SwitcherWindow {
    @MainActor
    func activate() {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        if app.isHidden { app.unhide() }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

        guard let element = element ?? AXWindow.elements(pid: pid)[id] else {
            // A window on another Space: Accessibility can't reach it, but activating its app
            // makes macOS switch to the Space it's on.
            app.activate(options: [.activateAllWindows])
            return
        }
        if isMinimized {
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, element)
    }
}
