import AppKit
import os
@preconcurrency import ScreenCaptureKit

/// Window previews, captured with ScreenCaptureKit. That needs the Screen Recording permission;
/// without it the switcher shows app icons instead. The last preview of each window is kept, so
/// the panel opens with something to show while fresh ones are captured.
@MainActor
final class ThumbnailProvider {
    static let shared = ThumbnailProvider()

    private let log = Logger(subsystem: "local.snap", category: "previews")
    private var cache: [CGWindowID: CGImage] = [:]

    static var hasAccess: Bool { CGPreflightScreenCaptureAccess() }

    private static var requested = false

    /// Shows the system Screen Recording prompt, at most once per launch, so opening the
    /// switcher without access doesn't nag. (Checking with CGPreflight never prompts.)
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

    /// Captures each window in order (the ones you're most likely to pick first) and reports
    /// every preview as it arrives.
    func capture(
        _ windows: [SwitcherWindow], pixelWidth: Int, update: @MainActor (CGWindowID, CGImage) -> Void
    ) async {
        guard Self.hasAccess else {
            log.error("no Screen Recording access")
            return
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        } catch {
            log.error("SCShareableContent failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        log.notice("capturing \(windows.count) windows, SCK lists \(content.windows.count)")

        var byID: [CGWindowID: SCWindow] = [:]
        for window in content.windows { byID[window.windowID] = window }
        cache = cache.filter { byID[$0.key] != nil } // forget closed windows

        for window in windows {
            if Task.isCancelled { return }
            guard let source = byID[window.id], source.frame.width > 0 else {
                log.notice("window \(window.id) not in SCK list")
                continue
            }
            let configuration = SCStreamConfiguration()
            let aspect = min(max(source.frame.height / source.frame.width, 0.2), 2)
            configuration.width = pixelWidth
            configuration.height = max(1, Int(CGFloat(pixelWidth) * aspect))
            configuration.showsCursor = false
            let filter = SCContentFilter(desktopIndependentWindow: source)
            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                cache[window.id] = image
                update(window.id, image)
            } catch {
                log.error("capture \(window.id) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
