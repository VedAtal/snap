import AppKit
import Combine
@preconcurrency import ScreenCaptureKit

/// Keeps each window's last preview, so the panel opens with something while fresh ones are captured.
@MainActor
final class ThumbnailProvider {
    static let shared = ThumbnailProvider()

    private var cache: [CGWindowID: CGImage] = [:]

    static var hasAccess: Bool { CGPreflightScreenCaptureAccess() }

    private static var requested = false

    /// At most once per launch, so opening the switcher without access doesn't nag.
    static func requestOnce() {
        guard !requested, !hasAccess else { return }
        requested = true
        CGRequestScreenCaptureAccess()
    }

    static func requestAccess() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func cached(for windows: [SwitcherWindow]) -> [CGWindowID: CGImage] {
        var result: [CGWindowID: CGImage] = [:]
        for window in windows { result[window.id] = cache[window.id] }
        return result
    }

    /// In list order, so the windows you're likeliest to pick come first.
    func capture(
        _ windows: [SwitcherWindow], pixelWidth: Int, update: @MainActor (CGWindowID, CGImage) -> Void
    ) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        else { return }

        var byID: [CGWindowID: SCWindow] = [:]
        for window in content.windows { byID[window.windowID] = window }
        cache = cache.filter { byID[$0.key] != nil } // forget closed windows

        for window in windows {
            if Task.isCancelled { return }
            guard let source = byID[window.id], source.frame.width > 0 else { continue }
            let configuration = SCStreamConfiguration()
            let aspect = min(max(source.frame.height / source.frame.width, 0.2), 2)
            configuration.width = pixelWidth
            configuration.height = max(1, Int(CGFloat(pixelWidth) * aspect))
            configuration.showsCursor = false
            let filter = SCContentFilter(desktopIndependentWindow: source)
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) {
                cache[window.id] = image
                update(window.id, image)
            }
        }
    }
}

@MainActor
final class ScreenRecordingStatus: ObservableObject {
    static let shared = ScreenRecordingStatus()
    @Published private(set) var isGranted = ThumbnailProvider.hasAccess

    func refresh() {
        if isGranted != ThumbnailProvider.hasAccess { isGranted = ThumbnailProvider.hasAccess }
    }
}
