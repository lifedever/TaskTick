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

    func restored(in defaults: UserDefaults = .standard) -> CGFloat {
        let width = CGFloat(defaults.double(forKey: key))
        return contains(width) ? width : ideal
    }

    func save(_ width: CGFloat, in defaults: UserDefaults = .standard) {
        // A collapsed sidebar reports zero. Keep its last expanded width.
        guard contains(width) else { return }
        defaults.set(Double(width), forKey: key)
    }
}

private struct RememberedSidebarWidth: ViewModifier {
    let sidebar: SidebarWidth
    @State private var initialWidth: CGFloat

    init(_ sidebar: SidebarWidth) {
        self.sidebar = sidebar
        // Keep the initial ideal stable. Feeding every drag back into the
        // live split view would compete with the user's divider movement.
        _initialWidth = State(initialValue: sidebar.restored())
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                sidebar.save(width)
            }
            .navigationSplitViewColumnWidth(min: sidebar.min, ideal: initialWidth, max: sidebar.max)
    }
}

extension View {
    func rememberedSidebarWidth(_ sidebar: SidebarWidth) -> some View {
        modifier(RememberedSidebarWidth(sidebar))
    }
}
