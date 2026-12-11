import AppKit
import SwiftUI

// No @State here either (see SettingsView); the view's state lives in SwitcherModel.

/// What the switcher panel shows. SwitcherController fills it in and moves the selection.
@MainActor
final class SwitcherModel: ObservableObject {
    static let previewSize = CGSize(width: 210, height: 131)
    static let padding: CGFloat = 20
    static let spacing: CGFloat = 10
    /// A preview, the title row under it, and the tile's padding.
    private static let cellSize = CGSize(width: previewSize.width + 16, height: previewSize.height + 42)

    @Published var windows: [SwitcherWindow] = []
    @Published var selected = 0
    @Published var thumbnails: [CGWindowID: CGImage] = [:]
    /// Set by layout(); the controller uses it for the up/down arrows.
    private(set) var columns = 1
    private(set) var contentSize = CGSize.zero
    var onPick: (Int) -> Void = { _ in }

    /// Returns the panel's size. Rows are balanced, and a tall list scrolls.
    func layout(maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let cell = Self.cellSize
        let count = max(windows.count, 1)
        let fit = max(1, Int((maxWidth - Self.padding * 2 + Self.spacing) / (cell.width + Self.spacing)))
        let rows = Int((Double(count) / Double(fit)).rounded(.up))
        columns = Int((Double(count) / Double(rows)).rounded(.up))
        let width = CGFloat(columns) * (cell.width + Self.spacing) - Self.spacing + Self.padding * 2
        let height = CGFloat(rows) * (cell.height + Self.spacing) - Self.spacing + Self.padding * 2
        contentSize = CGSize(width: width, height: min(height, maxHeight))
        return contentSize
    }

    /// Window indices, row by row.
    var rows: [[Int]] {
        stride(from: 0, to: windows.count, by: columns).map { Array($0 ..< min($0 + columns, windows.count)) }
    }
}

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: SwitcherModel.spacing) {
                    ForEach(model.rows, id: \.self) { row in
                        HStack(spacing: SwitcherModel.spacing) {
                            ForEach(row, id: \.self) { tile($0) }
                        }
                    }
                }
                .padding(SwitcherModel.padding)
            }
            .onChange(of: model.selected) { _, selected in
                if model.windows.indices.contains(selected) { proxy.scrollTo(model.windows[selected].id) }
            }
        }
        .frame(width: model.contentSize.width, height: model.contentSize.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    private func tile(_ index: Int) -> some View {
        let window = model.windows[index]
        let isSelected = index == model.selected
        let size = SwitcherModel.previewSize
        return VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.18))
                if let image = model.thumbnails[window.id] {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(2)
                } else if let icon = window.icon {
                    Image(nsImage: icon).resizable().scaledToFit().frame(width: size.width * 0.35)
                }
            }
            .frame(width: size.width, height: size.height)

            HStack(spacing: 6) {
                if let icon = window.icon {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                }
                Text(window.label).font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .frame(width: size.width, height: 20)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(isSelected ? Color.accentColor.opacity(0.35) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .id(window.id)
        .onTapGesture { model.onPick(index) }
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
