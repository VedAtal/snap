import AppKit
import Combine
import SwiftAppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Screen Recording permission, which window previews need. Like Accessibility in the
/// General section, it can be granted while Settings is open, so keep checking.
@MainActor
final class ScreenRecordingStatus: ObservableObject {
    static let shared = ScreenRecordingStatus()
    @Published private(set) var isGranted = ThumbnailProvider.hasAccess

    func refresh() {
        if isGranted != ThumbnailProvider.hasAccess { isGranted = ThumbnailProvider.hasAccess }
    }
}

/// Settings for the window switcher, shown between the snapping sections and General.
struct SwitcherSettingsSection: View {
    @ObservedObject var prefs: Preferences
    @ObservedObject private var screenRecording = ScreenRecordingStatus.shared
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Section {
            Toggle("Enable window switcher", isOn: $prefs.switcher.enabled)
            ShortcutField("Switch windows", shortcut: $prefs.switcher.trigger)
            ShortcutField("Switch windows of the current app", shortcut: $prefs.switcher.appTrigger)
        } header: {
            Text("Window Switcher")
        } footer: {
            Text("Hold the modifiers and press the key to cycle (⇧ goes back), then let go to switch. "
                + "While it's open: ←→↑↓ move, ↩ or a click picks, ⎋ cancels.")
                .foregroundStyle(.secondary)
        }

        Section("Windows Listed") {
            Picker("Show windows from", selection: $prefs.switcher.scope) {
                Text("All displays").tag(SwitcherSettings.Scope.allDisplays)
                Text("The display with the pointer").tag(SwitcherSettings.Scope.pointerDisplay)
            }
            Toggle("Include minimized and hidden windows", isOn: $prefs.switcher.includeMinimized)
            Toggle("Include windows on other Spaces", isOn: $prefs.switcher.includeOtherSpaces)
            ExcludedAppsList(prefs: prefs)
        }

        Section {
            Toggle("Show window previews", isOn: $prefs.switcher.showPreviews)
            Toggle("Show window titles", isOn: $prefs.switcher.showTitles)
            Picker("Size", selection: $prefs.switcher.tileSize) {
                ForEach(SwitcherSettings.TileSize.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            LabeledContent("Delay before showing") {
                HStack {
                    Slider(value: delay, in: 0 ... 500, step: 25).frame(width: 160)
                    Text("\(prefs.switcher.delayMs) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
                }
            }
            LabeledContent("Screen Recording access") {
                if screenRecording.isGranted {
                    Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Grant Access…", action: ThumbnailProvider.requestAccess)
                }
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("Previews need Screen Recording access. Without it the switcher shows app icons. "
                + "With a delay, a quick tap switches without the panel flashing up.")
                .foregroundStyle(.secondary)
        }

        Section {
            Toggle("State icons (minimized, hidden, full screen)", isOn: $prefs.switcher.showStateIcons)
            Toggle("Dock badges (unread counts)", isOn: $prefs.switcher.showBadges)
            Toggle("Display name (with more than one display)", isOn: $prefs.switcher.showDisplayName)
            Toggle("Number of windows the app has", isOn: $prefs.switcher.showWindowCount)
            Toggle("Document path", isOn: $prefs.switcher.showDocumentPath)
            Toggle("Memory use", isOn: $prefs.switcher.showMemory)
        } header: {
            Text("Shown on Each Window")
        } footer: {
            Text("Display, window count, path and memory share one line under the title. Memory is the app's "
                + "main process, so browsers use more than it shows.")
                .foregroundStyle(.secondary)
        }

        Section {
            Toggle("Buttons on each window (close, minimize, quit app)", isOn: $prefs.switcher.showActionButtons)
            Toggle("Action keys: ⌘W close, ⌘M minimize, ⌘H hide app, ⌘Q quit app", isOn: $prefs.switcher.actionKeysEnabled)
            Toggle("Type to filter by app, title or path", isOn: $prefs.switcher.searchEnabled)
        } header: {
            Text("While the Switcher Is Open")
        } footer: {
            Text("The buttons show on the selected window and the one under the pointer. Closing and minimizing "
                + "don't work for windows on other Spaces.")
                .foregroundStyle(.secondary)
        }

        Section {
            Button("Restore Switcher Defaults") { prefs.switcher = SwitcherSettings() }
        }
        .onReceive(timer) { _ in screenRecording.refresh() }
    }

    private var delay: Binding<Double> {
        Binding(get: { Double(prefs.switcher.delayMs) }, set: { prefs.switcher.delayMs = Int($0) })
    }
}

/// Apps that never show up in the switcher, with a way to add and remove them.
private struct ExcludedAppsList: View {
    @ObservedObject var prefs: Preferences

    var body: some View {
        LabeledContent("Hidden apps") {
            Button("Add App…", action: addApp)
        }
        ForEach(prefs.switcher.excludedApps, id: \.self) { bundleID in
            LabeledContent(Self.name(for: bundleID)) {
                Button("Remove") { prefs.switcher.excludedApps.removeAll { $0 == bundleID } }
            }
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Hide"
        panel.message = "Choose an app to leave out of the window switcher."
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
              !prefs.switcher.excludedApps.contains(id) else { return }
        prefs.switcher.excludedApps.append(id)
    }

    private static func name(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
