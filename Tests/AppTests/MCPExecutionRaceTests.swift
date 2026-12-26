import Foundation
import SwiftData
import TaskTickCore
import Testing

@testable import TaskTickApp

@MainActor
@Suite("MCP execution races", .serialized)
struct MCPExecutionRaceTests {
    private let store: ModelContainer
    private let task: ScheduledTask
    private let service: MCPTaskService
    private let executor = ScriptExecutor()
    private var args: [String: Any] { ["id": task.id.uuidString] }

    init() throws {
        store = try ModelContainer(
            for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var access = MCPAccess()
        access.enabled = true
        access.run = true
        service = MCPTaskService(context: store.mainContext, access: access, executor: executor)
        task = ScheduledTask(
            name: "isolated", scriptBody: "printf started", shell: "/bin/sh", isEnabled: false,
            timeoutSeconds: 12, notifyOnSuccess: false, notifyOnFailure: false)
        store.mainContext.insert(task)
        try store.mainContext.save()
    }

    private func waitUntil(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(7)
        while !check() && .now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try #require(check())
    }

    private func call(_ action: MCPTool) throws -> String {
        let reply = try service.call(action, args)
        return try #require(reply["execution_id"] as? String)
    }

    private func log(_ id: String) -> ExecutionLog? {
        task.executionLogs.first { $0.id.uuidString == id }
    }

    @Test func stopBeforeExecutorStarts() async throws {
        let id = try call(.run)
        // No actor hop between accepting the request and asking to stop it.
        let stopped = try call(.stop)
        #expect(stopped == id)
        try await waitUntil { log(id)?.finishedAt != nil }
        #expect(log(id)?.status == .cancelled)
        #expect(log(id)?.pid == nil)
        #expect(log(id)?.stdout?.contains("started") != true)
    }

    @Test func revokeWhilePending() async throws {
        let id = try call(.run)
        service.access.enabled = false
        service.access.enabled = true
        try await waitUntil { log(id)?.finishedAt != nil }
        #expect(log(id)?.status == .cancelled)
        #expect(log(id)?.pid == nil)
        #expect(log(id)?.stdout?.contains("started") != true)
    }

    enum QueueAction: CaseIterable { case stop, directCancel, revokeRun, disableAndRestore, unchanged }

    @Test(arguments: QueueAction.allCases)
    func waitingForSlot(_ action: QueueAction) async throws {
        // Hold the only slot outside the executor. No sleeps or competing
        // scripts are needed to force the interval between registration and spawn.
        let slot = DispatchSemaphore(value: 0)
        let queued = ScriptExecutor(executionSemaphore: slot)
        let client = MCPTaskService(context: store.mainContext, access: service.access, executor: queued)
        let reply = try client.call(.run, args)
        let id = try #require(reply["execution_id"] as? String)
        do {
            defer { slot.signal() }
            try await waitUntil { queued.activeExecutionID(for: task.id)?.uuidString == id }
            #expect(queued.runningProcesses[task.id] == nil)
            switch action {
            case .stop:
                let stopped = try client.call(.stop, args)
                #expect(stopped["status"] as? String == "stop_requested")
                #expect(stopped["execution_id"] as? String == id)
            case .directCancel:
                queued.cancel(taskId: task.id)
            case .revokeRun:
                client.access.run = false
            case .disableAndRestore:
                client.access.enabled = false
                client.access.enabled = true
            case .unchanged:
                client.access.edit.toggle()
            }
        }
        try await waitUntil { log(id)?.finishedAt != nil }
        if action == .unchanged {
            #expect(log(id)?.status == .success)
            #expect(log(id)?.stdout == "started")
        } else {
            #expect(log(id)?.status == .cancelled)
            #expect(log(id)?.pid == nil)
            #expect(log(id)?.exitCode == nil)
            #expect(log(id)?.stdout?.contains("started") != true)
        }
        #expect(!TaskScheduler.shared.runningTaskIDs.contains(task.id))
        #expect(queued.activeExecutionID(for: task.id) == nil)
    }

    @Test func restartWaitsForAdoptedProcessToExit() async throws {
        // "Adopt" only our disposable process group. The child announces when
        // it has installed SIG_IGN, so the three-second grace period is real.
        let previous = Process()
        let ready = Pipe()
        previous.executableURL = URL(fileURLWithPath: "/bin/sh")
        previous.arguments = ["-c", "trap '' TERM; printf ready; exec /bin/sleep 10"]
        previous.standardOutput = ready
        try previous.run()
        let pid = previous.processIdentifier
        defer { if previous.isRunning { kill(pid, SIGKILL) } }
        try #require(getpgid(pid) == pid)
        let marker = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: ready.fileHandleForReading.availableData)
            }
        }
        try #require(marker == Data("ready".utf8))
        let old = ExecutionLog(task: task, triggeredBy: .manual)
        old.pid = pid
        old.processStartTime = ProcessReconciler.startTime(pid: pid)
        store.mainContext.insert(old)
        task.scriptBody = "if kill -0 \(pid) 2>/dev/null; then printf overlap; else printf clean; fi"
        try store.mainContext.save()
        executor.adopt(taskID: task.id, pid: pid, log: old)
        let id = try call(.restart)
        #expect(try call(.restart) == id)
        let cliReady = Task {
            await executor.waitForRestart(taskID: task.id)
            return !ProcessReconciler.isAlive(pid: pid)
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(previous.isRunning)
        #expect(old.status == .running)
        #expect(old.finishedAt == nil)
        #expect(executor.adoptedProcesses[task.id] == pid)
        #expect(TaskScheduler.shared.runningTaskIDs.contains(task.id))
        #expect(log(id) == nil)
        try await waitUntil { log(id)?.finishedAt != nil }
        #expect(await cliReady.value)
        #expect(!ProcessReconciler.isAlive(pid: pid))
        #expect(executor.adoptedProcesses[task.id] == nil)
        #expect(old.status == .cancelled)
        let ended = try #require(old.finishedAt)
        let replacement = try #require(log(id))
        #expect(replacement.startedAt >= ended)
        #expect(replacement.stdout == "clean")
        #expect(replacement.status == .success)
    }

    @Test func oldCompletionCannotRemoveReplacement() async throws {
        task.scriptBody = "exec /bin/sleep 10"
        let old = Task { await executor.execute(task: task, modelContext: store.mainContext).status }
        try await waitUntil { executor.runningProcesses[task.id]?.isRunning == true }
        let first = try #require(executor.runningProcesses[task.id])
        let replacement = Task { await executor.execute(task: task, modelContext: store.mainContext).status }
        defer {
            if first.isRunning { first.terminate() }
            if let process = executor.runningProcesses[task.id], process.isRunning { process.terminate() }
        }
        try await waitUntil {
            guard let p = executor.runningProcesses[task.id] else { return false }
            return p !== first && p.isRunning
        }
        let second = try #require(executor.runningProcesses[task.id])
        defer { if second.isRunning { second.terminate() } }
        first.terminate()
        _ = await old.value
        #expect(executor.runningProcesses[task.id] === second)
        #expect(TaskScheduler.shared.runningTaskIDs.contains(task.id))
        executor.cancel(taskId: task.id)
        let status = await replacement.value
        #expect(status == .cancelled)
        #expect(!TaskScheduler.shared.runningTaskIDs.contains(task.id))
    }
}
