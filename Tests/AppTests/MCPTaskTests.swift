import Foundation
import SwiftData
import TaskTickCore
import Testing

@testable import TaskTickApp

@MainActor
@Suite("MCP task operations", .serialized)
struct MCPTaskTests {
    typealias Object = [String: Any]
    let container: ModelContainer
    let service: MCPTaskService
    init() throws {
        container = try ModelContainer(
            for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var access = MCPAccess()
        access.enabled = true
        access.edit = true
        access.run = true
        service = MCPTaskService(context: container.mainContext, access: access)
    }

    @Test func disabledAndRevoked() throws {
        service.access = MCPAccess()
        for tool in MCPTool.allCases {
            #expect(throws: MCPError.self) { try service.call(tool, [:]) }
        }
        service.access.enabled = true
        for tool in MCPTool.allCases where tool.permission != \.read {
            #expect(throws: MCPError.self) { try service.call(tool, [:]) }
        }
        #expect(try service.context.fetchCount(FetchDescriptor<ScheduledTask>()) == 0)
    }

    @Test func inputBoundaries() throws {
        let create: Object = ["name": "job", "script": "echo ok"]
        for change: Object in [
            ["name": "  "], ["script": ""], ["script_path": #filePath],
            ["scheduled_at": "tomorrow"], ["time_zone": "Invalid/Zone"], ["interval": 0],
            ["timeout_seconds": Int.max], ["interval": 2, "manual": true],
            ["cron": "* * * * *", "repeat": "daily"], ["unknown": true],
        ] {
            let arguments = create.merging(change) { _, new in new }
            #expect(throws: (any Error).self) { try service.call(.create, arguments) }
        }
        for page: Object in [["limit": 0], ["offset": -1], ["limit": 1, "offset": Int.max], ["id": "unknown"]] {
            #expect(throws: MCPError.self) { try service.call(.logs, page) }
        }
        #expect(try service.context.fetchCount(FetchDescriptor<ScheduledTask>()) == 0)
        let valid: Object = [
            "name": "job", "script": "true", "scheduled_at": "2025-06-01T12:34:56.000Z",
            "interval": 2, "unit": "second", "time_zone": "Asia/Shanghai", "timeout_seconds": -1,
        ]
        let result = try service.call(.create, valid)
        #expect(result["next_run_at"] is String)
        let count = try service.call(.status, [:])
        #expect(count["total"] as? Int == 1)
        #expect(count["enabled"] as? Int == 1)
    }

    @Test func logPageCapAndContinuation() throws {
        let task = ScheduledTask(name: "Pages", isEnabled: false)
        service.context.insert(task)
        for index in 0...200 {
            let log = ExecutionLog(task: task)
            log.startedAt = Date(timeIntervalSince1970: Double(index))
            log.status = .success
            service.context.insert(log)
        }
        try service.context.save()
        let defaults = try service.call(.logs, [:])
        #expect((defaults["logs"] as? [Object])?.count == 20)
        for requested in [200, 201, Int.max] {
            let first = try service.call(.logs, ["limit": requested])
            #expect((first["logs"] as? [Object])?.count == 200)
            let next = try #require(first["next_offset"] as? Int)
            #expect(next == 200)
            let last = try service.call(.logs, ["offset": next, "limit": requested])
            #expect((last["logs"] as? [Object])?.count == 1)
            #expect(last["next_offset"] == nil)
        }
    }

    @Test func history() throws {
        let task = ScheduledTask(name: "Nightly", isEnabled: false)
        let id = task.id.uuidString
        task.environmentVariables = ["TOKEN": "not-for-output"]
        service.context.insert(task)
        for (index, status) in [ExecutionStatus.success, .failure, .skipped].enumerated() {
            let log = ExecutionLog(task: task)
            log.startedAt = try Date("2026-01-01T23:59:00Z", strategy: .iso8601).addingTimeInterval(
                Double(index) * 60)
            log.status = status
            if status == .skipped { log.skipReason = .asleep }
            if status == .failure { log.stderr = "failed\n" }
            service.context.insert(log)
        }
        try service.context.save()
        let status = try service.call(.status, ["id": id])
        #expect((status["latest_event"] as? Object)?["skip_reason"] as? String == "asleep")
        #expect((status["last_execution"] as? Object)?["status"] as? String == "failure")
        let result = try service.call(
            .logs, ["from": "2026-01-01T23:59:00Z", "until": "2026-01-02T00:01:00Z", "limit": 1, "id": id])
        #expect(result["next_offset"] as? Int == 1)
        let first = try #require((result["logs"] as? [Object])?.first)
        #expect(first["status"] as? String == "failure")
        #expect(first["stderr"] == nil)
        let exec = try #require(first["execution_id"] as? String)
        let detail = try service.call(.logs, ["execution_id": exec, "status": "failure"])
        #expect((detail["logs"] as? [Object])?.first?["stderr"] as? String == "failed\n")
        let taskInfo = try service.call(.detail, ["id": id])
        #expect(taskInfo["environment_keys"] as? [String] == ["TOKEN"])
        #expect(
            !String(decoding: try JSONSerialization.data(withJSONObject: taskInfo), as: UTF8.self).contains(
                "not-for-output"))
    }

    @Test func changes() throws {
        let manual = try service.call(
            .create, ["name": "Shared", "script": "echo ok", "enabled": false])
        let cron = try service.call(
            .create, ["name": "Shared", "script_path": #filePath, "cron": "0 * * * *"])
        let id = try #require(manual["id"] as? String)
        let other = try #require(cron["id"] as? String)
        #expect(id != other)
        #expect(cron["next_run_at"] is String)
        let tasks = try service.call(.list, [:])
        #expect((tasks["tasks"] as? [Object])?.count == 2)
        let changed = try service.call(
            .update, ["id": id, "repeat": "daily", "scheduled_at": "2030-01-02T10:00:00+08:00", "enabled": true])
        #expect(changed["next_run_at"] is String)
        #expect(throws: (any Error).self) {
            try service.call(.update, ["id": id, "name": "bad", "cron": "invalid"])
        }
        let task = try service.call(.detail, ["id": id])
        #expect(task["name"] as? String == "Shared")
        #expect(task["script"] as? String == "echo ok")
        #expect(task["repeat"] as? String == "daily")
        let disabled = try service.call(.enable, ["id": id, "enabled": false])
        #expect(disabled["next_run_at"] is NSNull)
        #expect(try service.call(.stop, ["id": id])["status"] as? String == "not_running")
    }
    @Test func execution() async throws {
        let task = ScheduledTask(
            name: "MCP test", scriptBody: "exec /bin/sleep 10", shell: "/bin/sh", isEnabled: false,
            timeoutSeconds: 15, notifyOnSuccess: false, notifyOnFailure: false)
        service.context.insert(task)
        try service.context.save()
        let args = ["id": task.id.uuidString]
        let executor = ScriptExecutor.shared
        func waitFor(_ check: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(6)
            while !check() && Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }
            try #require(check())
        }
        func log(_ execution: String) throws -> Object? {
            let result = try service.call(.logs, ["execution_id": execution])
            return (result["logs"] as? [Object])?.first
        }
        let start = try service.call(.run, args)
        let first = try #require(start["execution_id"] as? String)
        defer { if executor.runningProcesses[task.id]?.isRunning == true { executor.cancel(taskId: task.id) } }
        try await waitFor { executor.runningProcesses[task.id]?.isRunning == true }
        let pid = try #require(executor.runningProcesses[task.id]?.processIdentifier)
        let duplicate = try service.call(.run, args)
        #expect(duplicate["status"] as? String == "already_running")
        #expect(duplicate["execution_id"] as? String == first)
        let restart = try service.call(.restart, args)
        let second = try #require(restart["execution_id"] as? String)
        try await waitFor {
            guard let p = executor.runningProcesses[task.id] else { return false }
            return p.isRunning && p.processIdentifier != pid
        }
        #expect(try log(first)?["status"] as? String == "cancelled")
        #expect(try log(second)?["status"] as? String == "running")
        let stop = try service.call(.stop, args)
        #expect(stop["execution_id"] as? String == second)
        try await waitFor { !TaskScheduler.shared.runningTaskIDs.contains(task.id) }
        #expect(try log(second)?["status"] as? String == "cancelled")
        task.scriptBody = "printf done"
        let successful = try service.call(.run, args)
        let last = try #require(successful["execution_id"] as? String)
        try await waitFor { task.executionCount == 3 && !TaskScheduler.shared.runningTaskIDs.contains(task.id) }
        #expect(try log(last)?["stdout"] as? String == "done")
        #expect(try log(last)?["exit_code"] as? Int == 0)
    }

    @Test func pastStart() throws {
        let task = ScheduledTask(scheduledDate: Date(timeIntervalSince1970: 0), repeatType: .custom)
        task.customIntervalUnit = .second
        task.customIntervalValue = 2
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: date) == date.addingTimeInterval(2))
        task.endRepeatType = .onDate
        task.endRepeatDate = date.addingTimeInterval(1)
        #expect(TaskScheduler.shared.computeNextRunDate(for: task, after: date) == nil)
    }
}
