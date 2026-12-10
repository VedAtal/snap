import AppKit
import Carbon.HIToolbox
import SwiftAppKit

/// Everything the window switcher lets you change. Saved as one JSON blob in UserDefaults.
/// Decoding tolerates missing keys, so adding a setting later never resets the others.
struct SwitcherSettings: Codable, Equatable {
    enum Scope: String, Codable, CaseIterable {
        case allDisplays, pointerDisplay
    }

    enum TileSize: String, Codable, CaseIterable {
        case small, medium, large

        /// Width of the preview area, in points.
        var width: CGFloat {
            switch self {
            case .small: 150
            case .medium: 210
            case .large: 290
            }
        }

        var title: String { rawValue.capitalized }
    }

    static let defaultTrigger = Shortcut(kVK_Tab, [.option])
    static let defaultAppTrigger = Shortcut(kVK_ANSI_Grave, [.option], label: "`")

    // Triggers
    var enabled = true
    /// Hold its modifiers and press its key to open the switcher; keep pressing the key to cycle.
    var trigger: Shortcut? = SwitcherSettings.defaultTrigger
    /// Same, but only lists the windows of the app in front.
    var appTrigger: Shortcut? = SwitcherSettings.defaultAppTrigger

    // Which windows
    var scope: Scope = .allDisplays
    var includeMinimized = true
    var includeOtherSpaces = true
    /// Bundle IDs of apps that never appear.
    var excludedApps: [String] = []

    // Look
    var showPreviews = true
    var showTitles = true
    var tileSize: TileSize = .medium
    /// How long to wait before showing the panel, so a quick ⌥Tab switches without a flash.
    var delayMs = 100

    // What each tile shows
    var showStateIcons = true
    var showBadges = true
    var showDisplayName = true
    var showWindowCount = true
    var showMemory = false
    var showDocumentPath = true

    // What you can do while it's open
    var showActionButtons = true
    var actionKeysEnabled = true
    var searchEnabled = true

    init() {}

    private enum CodingKeys: String, CodingKey {
        case enabled, trigger, appTrigger, scope, includeMinimized, includeOtherSpaces, excludedApps
        case showPreviews, showTitles, tileSize, delayMs
        case showStateIcons, showBadges, showDisplayName, showWindowCount, showMemory, showDocumentPath
        case showActionButtons, actionKeysEnabled, searchEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        enabled = value(.enabled, enabled)
        // An explicit null means "cleared", a missing key means "default".
        if c.contains(.trigger) { trigger = try c.decodeIfPresent(Shortcut.self, forKey: .trigger) }
        if c.contains(.appTrigger) { appTrigger = try c.decodeIfPresent(Shortcut.self, forKey: .appTrigger) }
        scope = value(.scope, scope)
        includeMinimized = value(.includeMinimized, includeMinimized)
        includeOtherSpaces = value(.includeOtherSpaces, includeOtherSpaces)
        excludedApps = value(.excludedApps, excludedApps)
        showPreviews = value(.showPreviews, showPreviews)
        showTitles = value(.showTitles, showTitles)
        tileSize = value(.tileSize, tileSize)
        delayMs = value(.delayMs, delayMs)
        showStateIcons = value(.showStateIcons, showStateIcons)
        showBadges = value(.showBadges, showBadges)
        showDisplayName = value(.showDisplayName, showDisplayName)
        showWindowCount = value(.showWindowCount, showWindowCount)
        showMemory = value(.showMemory, showMemory)
        showDocumentPath = value(.showDocumentPath, showDocumentPath)
        showActionButtons = value(.showActionButtons, showActionButtons)
        actionKeysEnabled = value(.actionKeysEnabled, actionKeysEnabled)
        searchEnabled = value(.searchEnabled, searchEnabled)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(trigger, forKey: .trigger) // nil is written as null
        try c.encode(appTrigger, forKey: .appTrigger)
        try c.encode(scope, forKey: .scope)
        try c.encode(includeMinimized, forKey: .includeMinimized)
        try c.encode(includeOtherSpaces, forKey: .includeOtherSpaces)
        try c.encode(excludedApps, forKey: .excludedApps)
        try c.encode(showPreviews, forKey: .showPreviews)
        try c.encode(showTitles, forKey: .showTitles)
        try c.encode(tileSize, forKey: .tileSize)
        try c.encode(delayMs, forKey: .delayMs)
        try c.encode(showStateIcons, forKey: .showStateIcons)
        try c.encode(showBadges, forKey: .showBadges)
        try c.encode(showDisplayName, forKey: .showDisplayName)
        try c.encode(showWindowCount, forKey: .showWindowCount)
        try c.encode(showMemory, forKey: .showMemory)
        try c.encode(showDocumentPath, forKey: .showDocumentPath)
        try c.encode(showActionButtons, forKey: .showActionButtons)
        try c.encode(actionKeysEnabled, forKey: .actionKeysEnabled)
        try c.encode(searchEnabled, forKey: .searchEnabled)
    }

    /// Whether tiles have a line under the title for display, window count, memory or path.
    var showsDetailLine: Bool { showDisplayName || showWindowCount || showMemory || showDocumentPath }
}
