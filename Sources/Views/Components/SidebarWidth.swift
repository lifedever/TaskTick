import SwiftUI

struct SidebarWidth {
    static let main = SidebarWidth(key: "sidebarWidth.main", min: 230, ideal: 270, max: 350)
    static let logs = SidebarWidth(key: "sidebarWidth.logs", min: 260, ideal: 320, max: nil)
    static let taskLogs = SidebarWidth(key: "sidebarWidth.taskLogs", min: 240, ideal: 240, max: nil)
    static let templates = SidebarWidth(key: "sidebarWidth.templates", min: 200, ideal: 240, max: 320)

    let key: String
    let min: CGFloat
    let ideal: CGFloat
    let max: CGFloat?

    private func contains(_ width: CGFloat) -> Bool {
        width >= min && width <= (max ?? .greatestFiniteMagnitude)
    }

    func restored(in defaults: UserDefaults = .standard) -> CGFloat? {
        let width = CGFloat(defaults.double(forKey: key))
        return contains(width) ? width : nil
    }

    func save(_ width: CGFloat, in defaults: UserDefaults = .standard) {
        // A collapsed sidebar reports zero. Keep its last expanded width.
        guard contains(width) else { return }
        defaults.set(Double(width), forKey: key)
    }
}

private struct RememberedSidebarWidth: ViewModifier {
    let sidebar: SidebarWidth
    @State private var initialWidth: CGFloat?
    @State private var restoring = true

    init(_ sidebar: SidebarWidth) {
        self.sidebar = sidebar
        // Keep the initial ideal stable. Feeding every drag back into the
        // live split view would compete with the user's divider movement.
        _initialWidth = State(initialValue: sidebar.restored())
    }

    func body(content: Content) -> some View {
        content
            .background {
                if restoring, let initialWidth {
                    SidebarRestoration(width: initialWidth) { restoring = false }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if initialWidth == nil || !restoring { sidebar.save(width) }
            }
            .navigationSplitViewColumnWidth(min: sidebar.min, ideal: initialWidth ?? sidebar.ideal, max: sidebar.max)
    }
}

// AppKit restores its autosaved divider after SwiftUI applies the ideal width.
// Finish that first layout before accepting geometry changes as new preferences.
private struct SidebarRestoration: NSViewRepresentable {
    let width: CGFloat
    let finished: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            defer { finished() }
            var parent = view.superview
            while let ancestor = parent {
                if let split = ancestor as? NSSplitView, split.isVertical,
                   let column = split.arrangedSubviews.first, view.isDescendant(of: column) {
                    guard !split.isSubviewCollapsed(column), column.frame.width != width else { return }
                    split.setPosition(width, ofDividerAt: 0)
                    split.window?.layoutIfNeeded()
                    return
                }
                parent = ancestor.superview
            }
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

extension View {
    func rememberedSidebarWidth(_ sidebar: SidebarWidth) -> some View {
        modifier(RememberedSidebarWidth(sidebar))
    }
}
