import AppKit
import SwiftUI

// No @State here either (see SettingsView); the view's state lives in SwitcherModel.

/// What the switcher panel shows. SwitcherController fills it in and moves the selection.
@MainActor
final class SwitcherModel: ObservableObject {
    struct Item: Identifiable {
        let index: Int
        let window: SwitcherWindow
        var id: CGWindowID { window.id }
    }

    /// The windows shown: all of them, or the ones matching what's been typed.
    @Published var windows: [SwitcherWindow] = []
    @Published var selected = 0
    @Published var thumbnails: [CGWindowID: CGImage] = [:]
    @Published var settings = SwitcherSettings()
    /// What's been typed to filter the list.
    @Published var query = ""
    /// Previews are on but macOS hasn't given Snap Screen Recording access: say so in the panel.
    @Published var needsScreenRecording = false
    @Published var hovered: CGWindowID?
    /// Set by layout(); the controller uses it for the up/down arrows.
    private(set) var columns = 1
    private(set) var contentSize = CGSize(width: 200, height: 80)
    var onPick: (Int) -> Void = { _ in }
    var onAction: (TileAction, Int) -> Void = { _, _ in }

    let padding: CGFloat = 20
    let spacing: CGFloat = 10
    let barHeight: CGFloat = 30
    private let tilePadding: CGFloat = 8

    var previewWidth: CGFloat { settings.tileSize.width }
    var previewHeight: CGFloat { previewWidth * 0.625 }
    private var cellWidth: CGFloat { previewWidth + tilePadding * 2 }
    private var cellHeight: CGFloat {
        previewHeight + (settings.showTitles ? 26 : 0) + (settings.showsDetailLine ? 16 : 0) + tilePadding * 2
    }

    var showsQuery: Bool { settings.searchEnabled && !query.isEmpty }

    /// Works out the grid for the current windows and returns the panel's size. Rows are balanced
    /// (10 windows in 2 rows of 5, not 8 and 2), and a tall list scrolls.
    func layout(maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let count = max(windows.count, 1)
        let fit = max(1, Int((maxWidth - padding * 2 + spacing) / (cellWidth + spacing)))
        let rows = Int((Double(count) / Double(fit)).rounded(.up))
        columns = Int((Double(count) / Double(rows)).rounded(.up))
        let width = CGFloat(columns) * cellWidth + CGFloat(columns - 1) * spacing + padding * 2
        let bars = (showsQuery ? barHeight : 0) + (needsScreenRecording ? barHeight : 0)
        let height = CGFloat(rows) * cellHeight + CGFloat(rows - 1) * spacing + padding * 2 + bars
        // Keep the panel wide enough for the search bar and the hint.
        let minWidth: CGFloat = needsScreenRecording ? 420 : (showsQuery ? 300 : 0)
        contentSize = CGSize(width: max(width, minWidth), height: min(height, maxHeight))
        return contentSize
    }

    var rows: [[Item]] {
        let items = windows.enumerated().map { Item(index: $0.offset, window: $0.element) }
        return stride(from: 0, to: items.count, by: columns).map { Array(items[$0 ..< min($0 + columns, items.count)]) }
    }
}

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel

    var body: some View {
        VStack(spacing: 0) {
            if model.showsQuery {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    Text(model.query).font(.body)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, model.padding)
                .padding(.top, 12)
                .frame(height: model.barHeight, alignment: .bottom)
            }
            grid
            if model.needsScreenRecording {
                Text("Allow Snap under Screen Recording in System Settings to see previews.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: model.barHeight)
            }
        }
        .frame(width: model.contentSize.width, height: model.contentSize.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    private var grid: some View {
        Group {
            if model.windows.isEmpty {
                Text(model.query.isEmpty ? "No windows" : "No matching windows")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: model.spacing) {
                            ForEach(Array(model.rows.enumerated()), id: \.offset) { _, row in
                                HStack(spacing: model.spacing) {
                                    ForEach(row) { item in
                                        SwitcherTile(
                                            window: item.window,
                                            image: model.thumbnails[item.window.id],
                                            isSelected: item.index == model.selected,
                                            isHovered: model.hovered == item.window.id,
                                            onAction: { model.onAction($0, item.index) },
                                            model: model
                                        )
                                        .id(item.window.id)
                                        .onTapGesture { model.onPick(item.index) }
                                        .onHover { inside in
                                            if inside { model.hovered = item.window.id }
                                            else if model.hovered == item.window.id { model.hovered = nil }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(model.padding)
                    }
                    .onChange(of: model.selected) { _, selected in
                        guard model.windows.indices.contains(selected) else { return }
                        proxy.scrollTo(model.windows[selected].id)
                    }
                }
            }
        }
    }
}

private struct SwitcherTile: View {
    let window: SwitcherWindow
    let image: CGImage?
    let isSelected: Bool
    let isHovered: Bool
    let onAction: (TileAction) -> Void
    @ObservedObject var model: SwitcherModel

    private var settings: SwitcherSettings { model.settings }

    /// "Studio Display · 3 windows · 420 MB · ~/Documents/notes.txt", whichever are on and known.
    private var details: String {
        var parts: [String] = []
        if settings.showDisplayName, let name = window.displayName { parts.append(name) }
        if settings.showWindowCount, window.windowCount > 1 { parts.append("\(window.windowCount) windows") }
        if settings.showMemory, let bytes = window.memoryBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))
        }
        if settings.showDocumentPath, let path = window.documentPath { parts.append(path) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.18))
                if settings.showPreviews, let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(2)
                } else if let icon = window.icon {
                    Image(nsImage: icon).resizable().scaledToFit().frame(width: model.previewWidth * 0.35)
                }
            }
            .frame(width: model.previewWidth, height: model.previewHeight)
            .overlay(alignment: .topLeading) { actionButtons }
            .overlay(alignment: .topTrailing) {
                if settings.showBadges, let badge = window.badge {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(.red))
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) { stateIcon }

            if settings.showTitles {
                HStack(spacing: 6) {
                    if let icon = window.icon {
                        Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                    }
                    Text(window.label).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .frame(width: model.previewWidth, height: 20)
            }
            if settings.showsDetailLine {
                Text(details)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: model.previewWidth, height: 10, alignment: .leading)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(isSelected ? Color.accentColor.opacity(0.35) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var actionButtons: some View {
        if settings.showActionButtons, isSelected || isHovered {
            HStack(spacing: 4) {
                actionButton(.close, symbol: "xmark.circle.fill", help: "Close window")
                actionButton(.minimize, symbol: "minus.circle.fill", help: "Minimize window")
                actionButton(.quitApp, symbol: "power.circle.fill", help: "Quit \(window.appName)")
            }
            .padding(5)
        }
    }

    @ViewBuilder private func actionButton(_ action: TileAction, symbol: String, help: String) -> some View {
        if WindowActivator.canPerform(action, on: window) {
            Button { onAction(action) } label: {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(.white, .black.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help(help)
        }
    }

    @ViewBuilder private var stateIcon: some View {
        if settings.showStateIcons {
            let symbol: String? = if window.isMinimized {
                "minus.circle.fill"
            } else if window.isHiddenApp {
                "eye.slash.circle.fill"
            } else if window.isFullScreen {
                "arrow.up.left.and.arrow.down.right.circle.fill"
            } else {
                nil
            }
            if let symbol {
                Image(systemName: symbol).foregroundStyle(.white, .gray).padding(5)
            }
        }
    }
}

/// A floating panel that never takes focus, so the window you came from keeps it until you pick.
@MainActor
final class SwitcherPanel: NSPanel {
    init(model: SwitcherModel) {
        super.init(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let hosting = NSHostingView(rootView: SwitcherView(model: model))
        hosting.sizingOptions = [] // the controller sets the size
        contentView = hosting
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present(size: CGSize, on screen: NSScreen) {
        setContentSize(size)
        let area = screen.visibleFrame
        setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2 + area.height * 0.04))
        orderFrontRegardless()
    }
}
