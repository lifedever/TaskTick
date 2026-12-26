import SwiftData
import SwiftUI
import Testing
import TaskTickCore
@testable import TaskTickApp

@MainActor
struct SidebarLayoutTests {
    @Test("四处侧栏拖动后各自恢复，收起侧栏不会清掉宽度")
    func reopenSidebars() async throws {
        let schema = Schema([ScheduledTask.self, ExecutionLog.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let task = ScheduledTask(name: "Layout")
        container.mainContext.insert(task)
        let log = ExecutionLog(task: task)
        log.status = .success
        log.stdout = "a   b   c"
        container.mainContext.insert(log)
        try container.mainContext.save()

        _ = NSApplication.shared
        let views: [(sidebar: SidebarWidth, target: CGFloat, make: () -> AnyView)] = [
            (.main, 307, { AnyView(MainWindowView(showingCrontabImport: .constant(false))) }),
            (.logs, 274, { AnyView(LogListView()) }),
            (.taskLogs, 288, { AnyView(TaskLogsView(task: task)) }),
            (.templates, 222, { AnyView(TemplateManagementView()) })
        ]
        let defaults = UserDefaults.standard
        let saved = views.map { ($0.sidebar.key, defaults.object(forKey: $0.sidebar.key)) }
        let openMain = WindowOpener.shared.openMain
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
            WindowOpener.shared.openMain = openMain
        }
        for (key, _) in saved { defaults.removeObject(forKey: key) }

        // Move all four dividers before recreating any view, so a shared key fails.
        for (sidebar, target, make) in views {
            try await withSplit(make().modelContainer(container)) { split, column in
                #expect(column.frame.width == sidebar.ideal, "\(sidebar.key)")
                split.setPosition(target, ofDividerAt: 0)
                split.window?.layoutIfNeeded()
                await Task.yield()
                #expect(column.frame.width == target, "\(sidebar.key)")
                #expect(sidebar.restored() == target, "\(sidebar.key)")
                split.setPosition(0, ofDividerAt: 0)
                split.window?.layoutIfNeeded()
                await Task.yield()
            }
        }
        for (sidebar, target, make) in views {
            try await withSplit(make().modelContainer(container)) { _, column in
                #expect(column.frame.width == target, "\(sidebar.key)")
            }
        }
    }

    // Host the real SwiftUI columns in a window that is never ordered on screen.
    private func withSplit(_ view: some View, check: (NSSplitView, NSView) async -> Void) async throws {
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 860, height: 580))
        window.layoutIfNeeded()
        await Task.yield()
        window.layoutIfNeeded()
        let split = try #require(findSplit(in: host.view))
        let column = try #require(split.arrangedSubviews.first)
        await check(split, column)
    }

    private func findSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView, split.isVertical { return split }
        for child in view.subviews {
            if let split = findSplit(in: child) { return split }
        }
        return nil
    }

    @Test("只记住展开时的宽度，日志侧栏不沿用其他窗口的上限")
    func expandedWidths() throws {
        let suite = "SidebarLayoutTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for sidebar in [SidebarWidth.main, .logs, .taskLogs, .templates] {
            let width = sidebar.max ?? 510
            sidebar.save(width, in: defaults)
            sidebar.save(0, in: defaults)
            #expect(sidebar.restored(in: defaults) == width)
            sidebar.save(sidebar.min, in: defaults)
            #expect(sidebar.restored(in: defaults) == sidebar.min)
        }
    }
}
