import AppKit
import Combine
import SwiftAppKit
import SwiftUI

// Note: no @State/@StateObject in here. In this SDK @State is a macro whose plugin only ships
// with full Xcode, and Snap is meant to build with just the Command Line Tools.

/// Snap's sections of the Settings window. SettingsForm adds the standard General section.
struct SettingsView: View {
    @ObservedObject var prefs: Preferences
    @ObservedObject private var screenRecording = ScreenRecordingStatus.shared
    // Screen Recording can be granted while this window is open, so keep checking.
    private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        SettingsForm(needsAccessibility: true, height: 860) {
            ForEach(WindowAction.groups, id: \.title) { group in
                Section {
                    ForEach(group.actions, id: \.self) { action in
                        ShortcutField(action.title, shortcut: binding(for: action), hotKey: action.rawValue)
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    Text(group.hint).foregroundStyle(.secondary)
                }
            }

            Section {
                ShortcutField("Switch windows", shortcut: $prefs.switcher.trigger)
                ShortcutField("Switch windows of the current app", shortcut: $prefs.switcher.appTrigger)
                Toggle("Show window previews", isOn: $prefs.switcher.showPreviews)
                if prefs.switcher.showPreviews, !screenRecording.isGranted {
                    LabeledContent("Screen Recording access (for previews)") {
                        Button("Grant Access…", action: ThumbnailProvider.requestAccess)
                    }
                }
                LabeledContent("Excluded apps") {
                    Button("Add App…", action: excludeApp)
                }
                ForEach(prefs.switcher.excludedApps, id: \.self) { bundleID in
                    LabeledContent(Self.appName(bundleID)) {
                        Button("Remove") { prefs.switcher.excludedApps.removeAll { $0 == bundleID } }
                    }
                }
            } header: {
                Text("Window Switcher")
            } footer: {
                Text("Hold the modifiers and press the key to cycle (⇧ goes back), then let go to switch.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Button("Restore Default Shortcuts") { prefs.restoreDefaultShortcuts() }
            } footer: {
                Text("Click a shortcut and type a new one. Esc cancels, ⌫ removes it.")
                    .foregroundStyle(.secondary)
            }
        }
        .onReceive(refreshTimer) { _ in screenRecording.refresh() }
    }

    private func binding(for action: WindowAction) -> Binding<Shortcut?> {
        Binding(get: { prefs.shortcut(for: action) }, set: { prefs.setShortcut($0, for: action) })
    }

    private func excludeApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Exclude"
        guard panel.runModal() == .OK, let id = panel.url.flatMap({ Bundle(url: $0)?.bundleIdentifier }),
              !prefs.switcher.excludedApps.contains(id) else { return }
        prefs.switcher.excludedApps.append(id)
    }

    private static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
