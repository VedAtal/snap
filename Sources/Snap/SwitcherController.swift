import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import os
import SwiftAppKit

/// The ⌥Tab switcher. Carbon hotkeys (what the snapping shortcuts use) can't see a modifier being
/// released, and "release ⌥ to switch" is the whole interaction, so this uses an event tap
/// instead. A tap that can swallow keys needs Accessibility, which Snap already asks for.
@MainActor
final class SwitcherController {
    private struct Session {
        /// The trigger's modifiers. Letting go of any of them picks the selected window.
        var heldModifiers: CGEventFlags
        var triggerKey: Int64
        var isShown = false
        var showTask: Task<Void, Never>?
        var thumbnailTask: Task<Void, Never>?
        /// Only for sessions started by a hotkey: watches for the modifiers being released.
        var releasePoll: Timer?
    }

    private static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]

    private let log = Logger(subsystem: "local.snap", category: "switcher")
    private let prefs: Preferences
    private let model = SwitcherModel()
    private lazy var panel = SwitcherPanel(model: model)
    private var settings: SwitcherSettings
    private var subscription: AnyCancellable?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var retryTimer: Timer?
    private var session: Session?
    /// Keys whose press we swallowed, so their release doesn't reach an app on its own.
    private var swallowed = Set<Int64>()
    /// Every window the session found, and what's been typed to narrow them down.
    private var allWindows: [SwitcherWindow] = []
    private var query = ""
    /// Chosen once per session, so the panel doesn't jump between displays while you cycle.
    private var panelScreen: NSScreen?
    /// When the event tap last handled a trigger, so its hotkey twin doesn't act on the same press.
    private var lastTapTrigger = Date.distantPast
    /// Names of the hotkeys that stand in for navigation keys during a hotkey-started session.
    private var navigationHotKeys: [String] = []

    init(prefs: Preferences) {
        self.prefs = prefs
        settings = prefs.switcher
        model.onPick = { [weak self] index in self?.commit(index: index) }
        model.onAction = { [weak self] action, index in self?.perform(action, at: index) }
    }

    func start() {
        ActivationTracker.shared.start()
        // @Published fires before the property changes, so use the value passed in.
        subscription = prefs.$switcher.sink { [weak self] new in
            self?.settings = new
            self?.model.settings = new
            self?.reconcile()
        }
        reconcile()
    }

    // MARK: - Event tap

    private func reconcile() {
        registerFallbackHotKeys()
        if settings.enabled {
            installTap()
        } else {
            removeTap()
            endSession()
        }
    }

    // MARK: - Fallback for Secure Event Input

    /// While a terminal shows a password prompt (or anything else turns on Secure Event Input),
    /// macOS hides keystrokes from event taps. Carbon hotkeys still work then, so the triggers
    /// are also registered as hotkeys. When the tap works it swallows the key first and these
    /// never fire; when it can't see the key, these start the switcher instead.
    private func registerFallbackHotKeys() {
        let center = HotKeyCenter.shared
        let triggers: [(name: String, shortcut: Shortcut?, appOnly: Bool)] = [
            ("switcher.trigger", settings.trigger, false),
            ("switcher.appTrigger", settings.appTrigger, true),
        ]
        for (name, shortcut, appOnly) in triggers {
            let shortcut = settings.enabled ? shortcut : nil
            center.register(name, shortcut) { [weak self] in
                if let shortcut { self?.hotKeyPressed(shortcut, appOnly: appOnly, reverse: false) }
            }
            var reversed = shortcut
            if var copy = shortcut, !copy.cocoaModifiers.contains(.shift) {
                copy.carbonModifiers |= UInt32(shiftKey)
                reversed = copy
            } else {
                reversed = nil
            }
            center.register(name + ".reverse", reversed) { [weak self] in
                if let shortcut { self?.hotKeyPressed(shortcut, appOnly: appOnly, reverse: true) }
            }
        }
        if !center.failed.isEmpty { log.notice("switcher hotkeys refused: \(center.failed.sorted().joined(separator: ","), privacy: .public)") }
    }

    private func hotKeyPressed(_ shortcut: Shortcut, appOnly: Bool, reverse: Bool) {
        // The tap handled this very press already.
        guard Date().timeIntervalSince(lastTapTrigger) > 0.15 else { return }
        if session != nil {
            move(by: reverse ? -1 : 1, wrapping: true)
            return
        }
        guard settings.enabled, !NSApp.isActive else { return }
        log.notice("started by hotkey (tap didn't see the key), secure input: \(IsSecureEventInputEnabled())")
        begin(appOnly: appOnly, reverse: reverse, modifiers: Self.cgFlags(for: shortcut),
              key: Int64(shortcut.keyCode), hotKey: shortcut)
    }

    /// With no tap events, the modifier release is found by polling, and the arrow keys, ⎋ and
    /// ↩ are registered as hotkeys for as long as the switcher is open.
    private func startFallbackInput(for shortcut: Shortcut) {
        session?.releasePoll = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollModifiers() }
        }
        let keys: [(String, Int, () -> Void)] = [
            ("left", kVK_LeftArrow, { [weak self] in self?.move(by: -1, wrapping: true) }),
            ("right", kVK_RightArrow, { [weak self] in self?.move(by: 1, wrapping: true) }),
            ("up", kVK_UpArrow, { [weak self] in self.map { $0.move(by: -$0.model.columns, wrapping: false) } }),
            ("down", kVK_DownArrow, { [weak self] in self.map { $0.move(by: $0.model.columns, wrapping: false) } }),
            ("escape", kVK_Escape, { [weak self] in self?.endSession() }),
            ("return", kVK_Return, { [weak self] in self?.commit() }),
        ]
        for (name, keyCode, action) in keys {
            let hotKey = "switcher.nav." + name
            HotKeyCenter.shared.register(hotKey, Shortcut(keyCode: UInt32(keyCode), carbonModifiers: shortcut.carbonModifiers, keyLabel: name), action: action)
            navigationHotKeys.append(hotKey)
        }
    }

    private func pollModifiers() {
        guard let session else { return }
        if !CGEventSource.flagsState(.combinedSessionState).contains(session.heldModifiers) { commit() }
    }

    private func installTap() {
        guard tap == nil else { return }
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<SwitcherController>.fromOpaque(refcon).takeUnretainedValue()
            // The tap runs on the main run loop, so this is the main thread.
            let swallow = MainActor.assumeIsolated { controller.handle(type, event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            // Accessibility isn't granted yet. Keep trying, so it starts working as soon as it is.
            log.notice("event tap not created (Accessibility granted: \(AXIsProcessTrusted()))")
            scheduleRetry()
            return
        }
        retryTimer?.invalidate()
        retryTimer = nil
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port
        tapSource = source
        log.notice("event tap installed")
    }

    private func removeTap() {
        retryTimer?.invalidate()
        retryTimer = nil
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.installTap() }
        }
    }

    // MARK: - Keys

    /// Returns true to swallow the event.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns a slow tap off. Don't leave the switcher stuck open.
            log.notice("tap disabled by macOS (type \(type.rawValue)), re-enabling")
            endSession()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .flagsChanged:
            if let session, !event.flags.contains(session.heldModifiers) { commit() }
            return false
        case .keyDown:
            return handleKeyDown(event)
        case .keyUp:
            return swallowed.remove(event.getIntegerValueField(.keyboardEventKeycode)) != nil
        default:
            return false
        }
    }

    private func handleKeyDown(_ event: CGEvent) -> Bool {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        if let session {
            // The modifier was released and we missed it.
            guard flags.contains(session.heldModifiers) else {
                commit()
                return false
            }
            swallowed.insert(key)
            switch Int(key) {
            case kVK_Escape: endSession()
            case kVK_Return, kVK_ANSI_KeypadEnter: commit()
            case kVK_LeftArrow: move(by: -1, wrapping: true)
            case kVK_RightArrow: move(by: 1, wrapping: true)
            case kVK_UpArrow: move(by: -model.columns, wrapping: false)
            case kVK_DownArrow: move(by: model.columns, wrapping: false)
            case kVK_Tab, Int(session.triggerKey):
                move(by: flags.contains(.maskShift) ? -1 : 1, wrapping: true)
            case kVK_Delete:
                if settings.searchEnabled, !query.isEmpty {
                    query.removeLast()
                    applyFilter(resetSelection: true)
                }
            default:
                // ⌘ plus a letter is an action (like in any Mac app); plain letters filter the list.
                // Everything is swallowed either way, so typing doesn't leak into the window behind.
                let commandHeld = flags.contains(.maskCommand) && !session.heldModifiers.contains(.maskCommand)
                if commandHeld {
                    if settings.actionKeysEnabled { performKey(Int(key)) }
                } else if settings.searchEnabled, let character = Self.typedCharacter(event) {
                    query.append(character)
                    applyFilter(resetSelection: true)
                }
            }
            return true
        }

        // Typing into Settings (recording a shortcut) must not open the switcher.
        guard settings.enabled, !HotKeyCenter.shared.isPaused, !NSApp.isActive else { return false }

        for (shortcut, appOnly) in [(settings.trigger, false), (settings.appTrigger, true)] {
            guard let shortcut, key == Int64(shortcut.keyCode) else { continue }
            let wanted = Self.cgFlags(for: shortcut)
            var held = flags.intersection(Self.modifierMask)
            // An extra ⇧ means "backwards", unless ⇧ is part of the trigger itself.
            let reverse = held.contains(.maskShift) && !wanted.contains(.maskShift)
            if reverse { held.remove(.maskShift) }
            guard held == wanted else { continue }

            swallowed.insert(key)
            lastTapTrigger = Date()
            // Holding the key down with no switcher open (e.g. no windows) shouldn't leak either.
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                begin(appOnly: appOnly, reverse: reverse, modifiers: wanted, key: key)
            }
            return true
        }
        return false
    }

    /// The character a key press types, ignoring ⌥ (which would turn "a" into "å").
    private static func typedCharacter(_ event: CGEvent) -> Character? {
        guard let chars = NSEvent(cgEvent: event)?.charactersIgnoringModifiers, chars.count == 1,
              let scalar = chars.unicodeScalars.first,
              scalar.value >= 32, scalar.value != 127, scalar.value < 0xF700 else { return nil }
        return chars.lowercased().first
    }

    private static func cgFlags(for shortcut: Shortcut) -> CGEventFlags {
        var flags: CGEventFlags = []
        let mods = shortcut.cocoaModifiers
        if mods.contains(.control) { flags.insert(.maskControl) }
        if mods.contains(.option) { flags.insert(.maskAlternate) }
        if mods.contains(.shift) { flags.insert(.maskShift) }
        if mods.contains(.command) { flags.insert(.maskCommand) }
        return flags
    }

    // MARK: - Session

    private func begin(appOnly: Bool, reverse: Bool, modifiers: CGEventFlags, key: Int64, hotKey: Shortcut? = nil) {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windows = WindowCatalog.windows(settings: settings, onlyPID: appOnly ? frontPID : nil)
        log.notice("begin: \(windows.count) windows")
        guard !windows.isEmpty else { return }

        model.settings = settings
        allWindows = windows
        query = ""
        model.query = ""
        model.windows = windows
        // The first window is the one you're in, so the first press goes to the next one.
        model.selected = reverse ? windows.count - 1 : min(1, windows.count - 1)
        model.thumbnails = ThumbnailProvider.shared.cached(for: windows)

        var session = Session(heldModifiers: modifiers, triggerKey: key)
        if settings.delayMs > 0 {
            let delay = settings.delayMs
            session.showTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(delay))
                if !Task.isCancelled { self?.showPanel() }
            }
        }
        self.session = session
        if let hotKey { startFallbackInput(for: hotKey) }
        if settings.delayMs <= 0 { showPanel() }
    }

    private func showPanel() {
        guard session != nil, session?.isShown == false else { return }
        session?.isShown = true

        model.needsScreenRecording = settings.showPreviews && !ThumbnailProvider.hasAccess
        let screen = layoutPanel()

        if model.needsScreenRecording { ThumbnailProvider.requestOnce() }
        guard settings.showPreviews, ThumbnailProvider.hasAccess else {
            Logger(subsystem: "local.snap", category: "previews")
                .notice("skipping previews: showPreviews=\(self.settings.showPreviews) access=\(ThumbnailProvider.hasAccess)")
            return
        }
        let windows = model.windows
        let pixelWidth = Int(settings.tileSize.width * screen.backingScaleFactor)
        session?.thumbnailTask = Task { [weak self] in
            await ThumbnailProvider.shared.capture(windows, pixelWidth: pixelWidth) { id, image in
                self?.model.thumbnails[id] = image
            }
        }
    }

    /// The display the window you're working in is on, which is where you're looking (the pointer
    /// can be on another display). Falls back to the pointer's display.
    private func workingScreen() -> NSScreen {
        if let frame = AXWindow.focused()?.frame, let mainHeight = NSScreen.screens.first?.frame.height {
            // Accessibility's coordinates start at the top-left of the main display; AppKit's at the bottom-left.
            let center = NSPoint(x: frame.midX, y: mainHeight - frame.midY)
            if let screen = NSScreen.screens.first(where: { NSMouseInRect(center, $0.frame, false) }) { return screen }
        }
        return NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Sizes and places the panel for the current windows, centered on the working display.
    @discardableResult
    private func layoutPanel() -> NSScreen {
        let screen = panelScreen ?? workingScreen()
        panelScreen = screen
        let area = screen.visibleFrame
        let size = model.layout(maxWidth: area.width * 0.92, maxHeight: area.height * 0.85)
        panel.present(size: size, on: screen)
        return screen
    }

    /// ⌘W closes the selected window, ⌘Q quits its app, ⌘M minimizes it, ⌘H hides its app.
    private func performKey(_ key: Int) {
        let action: TileAction
        switch key {
        case kVK_ANSI_W: action = .close
        case kVK_ANSI_Q: action = .quitApp
        case kVK_ANSI_M: action = .minimize
        case kVK_ANSI_H: action = .hideApp
        default: return
        }
        perform(action, at: model.selected)
    }

    /// Does `action` to a window from the switcher (a tile's buttons, or ⌘ plus a key) and updates the list.
    private func perform(_ action: TileAction, at index: Int) {
        guard session != nil, model.windows.indices.contains(index) else { return }
        let window = model.windows[index]
        let done: Bool
        switch action {
        case .close: done = WindowActivator.canPerform(.close, on: window) && WindowActivator.close(window)
        case .minimize: done = WindowActivator.canPerform(.minimize, on: window) && WindowActivator.minimize(window)
        case .quitApp: done = WindowActivator.quit(window)
        case .hideApp: done = WindowActivator.hide(window)
        }
        guard done else {
            NSSound.beep()
            return
        }
        showPanel()

        switch action {
        case .close:
            allWindows.removeAll { $0.id == window.id }
        case .quitApp:
            allWindows.removeAll { $0.pid == window.pid }
        case .minimize:
            // It stays in the list, marked, unless minimized windows are turned off.
            if settings.includeMinimized { markMinimized(window.id) } else { allWindows.removeAll { $0.id == window.id } }
        case .hideApp:
            if settings.includeMinimized {
                for i in allWindows.indices where allWindows[i].pid == window.pid { allWindows[i].isHiddenApp = true }
            } else {
                allWindows.removeAll { $0.pid == window.pid }
            }
        }
        if allWindows.isEmpty {
            endSession()
            return
        }
        applyFilter(resetSelection: false, previousIndex: index)
    }

    private func markMinimized(_ id: CGWindowID) {
        if let i = allWindows.firstIndex(where: { $0.id == id }) { allWindows[i].isMinimized = true }
    }

    /// Shows the windows that match what's been typed (all of them when nothing has), and resizes the panel.
    private func applyFilter(resetSelection: Bool, previousIndex: Int? = nil) {
        showPanel()
        let selectedID = model.windows.indices.contains(model.selected) ? model.windows[model.selected].id : nil
        let words = query.split(separator: " ")
        let matches = words.isEmpty ? allWindows : allWindows.filter { window in
            let haystack = "\(window.appName) \(window.title) \(window.documentPath ?? "")".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        model.windows = matches
        model.query = query
        if resetSelection {
            model.selected = 0
        } else if let selectedID, let kept = matches.firstIndex(where: { $0.id == selectedID }) {
            model.selected = kept
        } else {
            // The selected window is gone: the next one takes its place.
            model.selected = max(0, min(previousIndex ?? model.selected, matches.count - 1))
        }
        layoutPanel()
    }

    private func move(by delta: Int, wrapping: Bool) {
        let count = model.windows.count
        guard count > 0 else { return }
        // A second press while the panel is still waiting out its delay shows it right away.
        showPanel()
        if wrapping {
            model.selected = ((model.selected + delta) % count + count) % count
        } else if model.windows.indices.contains(model.selected + delta) {
            model.selected += delta
        }
    }

    private func commit(index: Int? = nil) {
        guard session != nil else { return }
        if let index { model.selected = index }
        let target = model.windows.indices.contains(model.selected) ? model.windows[model.selected] : nil
        endSession()
        if let target { WindowActivator.activate(target) }
    }

    private func endSession() {
        session?.showTask?.cancel()
        session?.thumbnailTask?.cancel()
        session?.releasePoll?.invalidate()
        for name in navigationHotKeys { HotKeyCenter.shared.unregister(name) }
        navigationHotKeys = []
        session = nil
        panel.orderOut(nil)
        allWindows = []
        query = ""
        panelScreen = nil
        model.query = ""
        model.windows = []
    }
}
