import AppKit
import Carbon.HIToolbox
import Combine
import SwiftAppKit

/// Carbon hotkeys can't see a modifier being released, and "release ⌥ to switch" is the whole
/// interaction, so the switcher runs on an event tap (which needs Accessibility).
@MainActor
final class SwitcherController {
    private struct Session {
        /// The trigger's modifiers. Letting go of any of them picks the selected window.
        let heldModifiers: CGEventFlags
        let triggerKey: Int64
        var isShown = false
        var showTask: Task<Void, Never>?
        var thumbnailTask: Task<Void, Never>?
        /// Only for sessions started by a hotkey: watches for the modifiers being released.
        var releasePoll: Timer?
    }

    /// So a quick press switches without the panel flashing up.
    private static let showDelay = Duration.milliseconds(100)
    private static let modifierMask: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]

    /// Keys that work the same whether the tap or the fallback hotkeys see them.
    private static let navigation: [Int: @MainActor (SwitcherController) -> Void] = [
        kVK_Escape: { $0.endSession() },
        kVK_Return: { $0.commit() },
        kVK_ANSI_KeypadEnter: { $0.commit() },
        kVK_LeftArrow: { $0.move(by: -1) },
        kVK_RightArrow: { $0.move(by: 1) },
        kVK_UpArrow: { $0.move(by: -$0.model.columns, wrapping: false) },
        kVK_DownArrow: { $0.move(by: $0.model.columns, wrapping: false) },
    ]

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
    /// When the event tap last handled a trigger, so its hotkey twin doesn't act on the same press.
    private var lastTapTrigger = Date.distantPast

    init(prefs: Preferences) {
        self.prefs = prefs
        settings = prefs.switcher
        model.onPick = { [weak self] index in self?.commit(index: index) }
    }

    func start() {
        ActivationTracker.shared.start()
        // @Published fires before the property changes, so use the value passed in.
        subscription = prefs.$switcher.dropFirst().sink { [weak self] new in
            self?.settings = new
            self?.reconcile()
        }
        reconcile()
    }

    private var triggers: [(shortcut: Shortcut?, appOnly: Bool)] {
        [(settings.trigger, false), (settings.appTrigger, true)]
    }

    private func reconcile() {
        registerFallbackHotKeys()
        if triggers.contains(where: { $0.shortcut != nil }) {
            installTap()
        } else {
            removeTap()
            endSession()
        }
    }

    // MARK: - Fallback for Secure Event Input

    /// Secure Event Input hides keys from event taps but not from Carbon hotkeys, so the triggers
    /// are registered as both.
    private func registerFallbackHotKeys() {
        for (shortcut, appOnly) in triggers {
            let name = appOnly ? "switcher.app" : "switcher"
            HotKeyCenter.shared.register(name, shortcut) { [weak self] in
                if let shortcut { self?.hotKeyPressed(shortcut, appOnly: appOnly, reverse: false) }
            }
            let reversed = shortcut.flatMap { trigger in
                trigger.cocoaModifiers.contains(.shift) ? nil
                    : Shortcut(Int(trigger.keyCode), trigger.cocoaModifiers.union(.shift), label: trigger.keyLabel)
            }
            HotKeyCenter.shared.register(name + ".reverse", reversed) { [weak self] in
                if let shortcut { self?.hotKeyPressed(shortcut, appOnly: appOnly, reverse: true) }
            }
        }
    }

    private func hotKeyPressed(_ shortcut: Shortcut, appOnly: Bool, reverse: Bool) {
        // The tap handled this very press already.
        guard Date().timeIntervalSince(lastTapTrigger) > 0.15 else { return }
        if session != nil {
            move(by: reverse ? -1 : 1)
            return
        }
        guard !NSApp.isActive else { return }
        begin(appOnly: appOnly, reverse: reverse, modifiers: Self.cgFlags(for: shortcut),
              key: Int64(shortcut.keyCode), hotKey: shortcut)
    }

    /// With no tap events, poll for the modifiers' release and take the navigation keys as hotkeys.
    private func startFallbackInput(for shortcut: Shortcut) {
        session?.releasePoll = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollModifiers() }
        }
        for (key, action) in Self.navigation {
            let hotKey = Shortcut(keyCode: UInt32(key), carbonModifiers: shortcut.carbonModifiers, keyLabel: "\(key)")
            HotKeyCenter.shared.register("switcher.nav.\(key)", hotKey) { [weak self] in self.map(action) }
        }
    }

    private func pollModifiers() {
        guard let session else { return }
        if !CGEventSource.flagsState(.combinedSessionState).contains(session.heldModifiers) { commit() }
    }

    // MARK: - Event tap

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
            // Accessibility isn't granted yet: retry until it is.
            scheduleRetry()
            return
        }
        retryTimer?.invalidate()
        retryTimer = nil
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port
        tapSource = source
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

    /// Returns true to swallow the event.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns a slow tap off. Don't leave the switcher stuck open.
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
            // Every key is swallowed while open, so typing doesn't leak into the window behind.
            swallowed.insert(key)
            if let action = Self.navigation[Int(key)] {
                action(self)
            } else if Int(key) == kVK_Tab || key == session.triggerKey {
                move(by: flags.contains(.maskShift) ? -1 : 1)
            }
            return true
        }

        // Typing into Settings (recording a shortcut) must not open the switcher.
        guard !HotKeyCenter.shared.isPaused, !NSApp.isActive else { return false }

        for (shortcut, appOnly) in triggers {
            guard let shortcut, key == Int64(shortcut.keyCode) else { continue }
            let wanted = Self.cgFlags(for: shortcut)
            var held = flags.intersection(Self.modifierMask)
            // An extra ⇧ means "backwards", unless ⇧ is part of the trigger itself.
            let reverse = held.contains(.maskShift) && !wanted.contains(.maskShift)
            if reverse { held.remove(.maskShift) }
            guard held == wanted else { continue }

            swallowed.insert(key)
            lastTapTrigger = Date()
            // Key repeat with no switcher open shouldn't leak either.
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                begin(appOnly: appOnly, reverse: reverse, modifiers: wanted, key: key)
            }
            return true
        }
        return false
    }

    private static func cgFlags(for shortcut: Shortcut) -> CGEventFlags {
        // NSEvent and CGEvent use the same bits for ⌃⌥⇧⌘.
        CGEventFlags(rawValue: UInt64(shortcut.cocoaModifiers.rawValue))
    }

    // MARK: - Session

    private func begin(appOnly: Bool, reverse: Bool, modifiers: CGEventFlags, key: Int64, hotKey: Shortcut? = nil) {
        let onlyPID = appOnly ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let windows = WindowCatalog.windows(excluding: settings.excludedApps, onlyPID: onlyPID)
        guard !windows.isEmpty else { return }

        model.windows = windows
        // The first window is the one you're in, so the first press goes to the next one.
        model.selected = reverse ? windows.count - 1 : min(1, windows.count - 1)
        model.thumbnails = settings.showPreviews ? ThumbnailProvider.shared.cached(for: windows) : [:]

        session = Session(heldModifiers: modifiers, triggerKey: key)
        if let hotKey { startFallbackInput(for: hotKey) }
        session?.showTask = Task { [weak self] in
            try? await Task.sleep(for: Self.showDelay)
            if !Task.isCancelled { self?.showPanel() }
        }
    }

    private func showPanel() {
        guard session?.isShown == false else { return }
        session?.isShown = true

        let screen = workingScreen()
        let area = screen.visibleFrame
        panel.present(size: model.layout(maxWidth: area.width * 0.92, maxHeight: area.height * 0.85), on: screen)

        guard settings.showPreviews else { return }
        guard ThumbnailProvider.hasAccess else {
            ThumbnailProvider.requestOnce()
            return
        }
        let windows = model.windows
        let pixelWidth = Int(SwitcherModel.previewSize.width * screen.backingScaleFactor)
        session?.thumbnailTask = Task { [weak self] in
            await ThumbnailProvider.shared.capture(windows, pixelWidth: pixelWidth) { id, image in
                self?.model.thumbnails[id] = image
            }
        }
    }

    /// The focused window's display, which is where you're looking; else the pointer's.
    private func workingScreen() -> NSScreen {
        if let frame = AXWindow.focused()?.frame,
           let screen = NSScreen.screens.first(where: { AXWindow.axRect($0.frame).contains(CGPoint(x: frame.midX, y: frame.midY)) }) {
            return screen
        }
        return NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func move(by delta: Int, wrapping: Bool = true) {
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
        let target = model.windows.indices.contains(index ?? model.selected) ? model.windows[index ?? model.selected] : nil
        endSession()
        target?.activate()
    }

    private func endSession() {
        session?.showTask?.cancel()
        session?.thumbnailTask?.cancel()
        session?.releasePoll?.invalidate()
        for key in Self.navigation.keys { HotKeyCenter.shared.unregister("switcher.nav.\(key)") }
        session = nil
        panel.orderOut(nil)
        model.windows = []
    }
}
