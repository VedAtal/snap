import AppKit
import SwiftAppKit
import SwiftUI

// No @State here either (see SettingsView); the view's state lives in SwitcherModel.

/// What the switcher panel shows. SwitcherController fills it in and moves the selection.
@MainActor
final class SwitcherModel: ObservableObject {
    static let previewSize = CGSize(width: 210, height: 131)
    static let padding: CGFloat = 16
    static let spacing: CGFloat = 8
    static let tilePadding: CGFloat = 10
    /// A preview, the title row under it, and the tile's padding.
    private static let cellSize = CGSize(
        width: previewSize.width + tilePadding * 2, height: previewSize.height + 28 + tilePadding * 2
    )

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
                .animation(.easeOut(duration: 0.12), value: model.selected)
            }
            .onChange(of: model.selected) { _, selected in
                if model.windows.indices.contains(selected) { proxy.scrollTo(model.windows[selected].id) }
            }
        }
        .frame(width: model.contentSize.width, height: model.contentSize.height)
    }

    private func tile(_ index: Int) -> some View {
        let window = model.windows[index]
        let isSelected = index == model.selected
        let size = SwitcherModel.previewSize
        return VStack(spacing: 10) {
            Group {
                if let image = model.thumbnails[window.id] {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                } else if let icon = window.icon {
                    Image(nsImage: icon).resizable().frame(width: 64, height: 64)
                }
            }
            .frame(width: size.width, height: size.height)

            HStack(spacing: 6) {
                if let icon = window.icon {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                }
                Text(window.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(width: size.width, height: 18)
        }
        .padding(SwitcherModel.tilePadding)
        .background { if isSelected { Color.clear.panelTile(highlighted: true, cornerRadius: 12) } }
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

        // The same frosted look as the menu bar panel, behind the whole switcher.
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        let radius: CGFloat = 18
        let mask = NSImage(size: NSSize(width: radius * 2 + 1, height: radius * 2 + 1), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        background.maskImage = mask

        let hosting = NSHostingView(rootView: SwitcherView(model: model))
        hosting.sizingOptions = [] // the controller sets the size
        hosting.autoresizingMask = [.width, .height]
        background.addSubview(hosting)
        contentView = background
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present(size: CGSize, on screen: NSScreen) {
        setContentSize(size)
        let area = screen.visibleFrame
        setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2 + area.height * 0.04))
        invalidateShadow()
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            animator().alphaValue = 1
        }
    }
}
