import Foundation
import SwiftData
import TaskTickCore

@MainActor
final class MCPTaskService {
    typealias Object = [String: Any]
    let context: ModelContext
    private let scheduler = TaskScheduler.shared
    private let executor: ScriptExecutor
    private var pending: [UUID: UUID] = [:]
    // Re-enabling a grant must not revive work queued before revocation.
    private var grantID = UUID()
    var access: MCPAccess {
        didSet {
            if !access.enabled || !access.run { grantID = UUID() }
        }
    }

    init(context: ModelContext, access: MCPAccess, executor: ScriptExecutor = .shared) {
        self.context = context
        self.access = access
        self.executor = executor
    }

    func call(_ tool: MCPTool, _ args: Object) throws -> Object {
        guard access.tools.contains(tool) else { throw MCPError("Access denied by TaskTick.") }
        try tool.validate(args)
        let id = try uuid(args["id"])
        if tool == .list || (tool == .status && id == nil) {
            let all = try context.fetch(FetchDescriptor<ScheduledTask>(sortBy: [SortDescriptor(\.serialNumber)]))
            if tool == .list { return ["tasks": all.map { summary($0) }] }
            return [
                "total": all.count, "enabled": all.filter(\.isEnabled).count,
                "running": all.filter { scheduler.runningTaskIDs.contains($0.id) }.map { $0.id.uuidString },
            ]
        }
        if tool == .logs { return try logs(args, id: id) }
        if tool == .create { return try save(nil, args) }
        guard let id,
            let task = try context.fetch(
                FetchDescriptor<ScheduledTask>(
                    predicate: #Predicate { $0.id == id })
            ).first
        else { throw MCPError("Task not found.") }
        switch tool {
        case .detail: return summary(task, details: true)
        case .status:
            var result = summary(task)
            var query = FetchDescriptor<ExecutionLog>()
            let running = ExecutionStatus.running.rawValue
            let skipped = ExecutionStatus.skipped.rawValue
            query.predicate = #Predicate {
                $0.task?.id == id && $0.statusRaw != running && $0.statusRaw != skipped
            }
            query.sortBy = [SortDescriptor(\.startedAt, order: .reverse)]
            query.fetchLimit = 1
            if let last = try context.fetch(query).first { result["last_execution"] = info(last) }
            if let event = try context.fetch(ExecutionLogQuery.recent(taskID: id, limit: 1)).first {
                result["latest_event"] = info(event)
            }
            return result
        case .update, .enable: return try save(task, args)
        case .run, .stop, .restart: return try control(tool, task: task)
        default: throw MCPError("Unknown action.")
        }
    }

    private func uuid(_ value: Any?) throws -> UUID? {
        guard let string = value as? String else { return nil }
        guard let id = UUID(uuidString: string) else { throw MCPError("Expected a UUID.") }
        return id
    }

    private func date(_ value: Any?) throws -> Date? {
        guard let string = value as? String else { return nil }
        let precise = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        guard let date = (try? Date(string, strategy: .iso8601)) ?? (try? precise.parse(string)) else {
            throw MCPError("Expected ISO 8601 with time zone.")
        }
        return date
    }

    private func summary(_ task: ScheduledTask, details: Bool = false) -> Object {
        var result: Object = [
            "id": task.id.uuidString, "number": task.serialNumber, "name": task.name,
            "enabled": task.isEnabled, "running": scheduler.runningTaskIDs.contains(task.id),
            "manual": task.isManualOnly, "schedule": task.isManualOnly ? "manual" : task.repeatDisplayName,
            "time_zone": task.scheduleCalendar.timeZone.identifier,
        ]
        result["next_run_at"] = task.nextRunAt?.ISO8601Format() ?? NSNull() as Any
        result["last_run_at"] = task.lastRunAt?.ISO8601Format()
        result["cron"] = task.cronExpression
        guard details else { return result }
        result["scheduled_at"] = task.scheduledDate?.ISO8601Format()
        result["repeat"] = task.repeatTypeRaw
        result["additional_times"] = task.additionalTimes.map {
            String(format: "%02d:%02d", $0.hour ?? 0, $0.minute ?? 0)
        }
        result["interval"] = task.customIntervalValue
        result["unit"] = task.customIntervalUnitRaw
        result["end_repeat"] = task.endRepeatTypeRaw
        result["end_date"] = task.endRepeatDate?.ISO8601Format()
        result["end_count"] = task.endRepeatCount
        result["jitter_seconds"] = task.jitterSeconds
        result["timeout_seconds"] = task.timeoutSeconds
        result["shell"] = task.shell
        result["cwd"] = task.workingDirectory
        result["run_missed"] = task.runMissedExecution
        result["run_on_launch"] = task.runOnLaunch
        result["environment_keys"] = task.environmentVariables?.keys.sorted() ?? []
        if let shortcut = task.shortcutName {
            result["shortcut"] = shortcut
        } else if let path = task.scriptFilePath {
            result["script_path"] = path
        } else {
            result["script"] = task.scriptBody
        }
        return result
    }

    private func info(_ log: ExecutionLog) -> Object {
        var item: Object = [
            "execution_id": log.id.uuidString, "status": log.statusRaw,
            "started_at": log.startedAt.ISO8601Format(), "trigger": log.triggeredByRaw,
        ]
        item["id"] = log.task?.id.uuidString
        item["finished_at"] = log.finishedAt?.ISO8601Format()
        item["exit_code"] = log.exitCode
        item["duration_ms"] = log.durationMs
        item["skip_reason"] = log.skipReasonRaw
        return item
    }

    private func logs(_ args: Object, id: UUID?) throws -> Object {
        let execution = try uuid(args["execution_id"])
        let status = args["status"] as? String
        let from = try date(args["from"]) ?? .distantPast
        let until = try date(args["until"]) ?? .distantFuture
        let offset = args["offset"] as? Int ?? 0
        let limit = min(args["limit"] as? Int ?? 20, MCPTool.maxLogPageSize)
        guard offset >= 0, limit > 0, offset < Int.max - limit else {
            throw MCPError("Expected offset ≥ 0 and limit > 0 within integer range.")
        }
        let predicate: Predicate<ExecutionLog>
        if let execution {
            predicate = #Predicate { $0.id == execution }
        } else if let id, let status {
            predicate = #Predicate {
                $0.task?.id == id && $0.statusRaw == status && $0.startedAt >= from && $0.startedAt < until
            }
        } else if let id {
            predicate = #Predicate { $0.task?.id == id && $0.startedAt >= from && $0.startedAt < until }
        } else if let status {
            predicate = #Predicate { $0.statusRaw == status && $0.startedAt >= from && $0.startedAt < until }
        } else {
            predicate = #Predicate { $0.startedAt >= from && $0.startedAt < until }
        }
        var query = FetchDescriptor(
            predicate: predicate, sortBy: [SortDescriptor(\.startedAt, order: .reverse), SortDescriptor(\.id)])
        query.fetchLimit = limit + 1
        query.fetchOffset = offset
        var rows = try context.fetch(query)
        if execution != nil {
            rows = rows.filter {
                (id == nil || $0.task?.id == id) && (status == nil || $0.statusRaw == status)
                    && $0.startedAt >= from && $0.startedAt < until
            }
        }
        var result: Object = [
            "logs": rows.prefix(limit).map { log in
                var item = info(log)
                if execution != nil {
                    item["stdout"] = log.stdout
                    item["stderr"] = log.stderr
                }
                return item
            }
        ]
        if rows.count > limit { result["next_offset"] = offset + limit }
        if let execution, pending.values.contains(execution) { result["pending"] = true }
        return result
    }

    private func save(_ existing: ScheduledTask?, _ args: Object) throws -> Object {
        // Finish validation before touching a registered SwiftData object.
        let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let script = args["script"] as? String
        let path = (args["script_path"] as? String).map(TaskEditorView.normalizePath)
        if name == "" || script?.trimmingCharacters(in: .whitespacesAndNewlines) == "" {
            throw MCPError("Task name and script cannot be blank.")
        }
        if (script != nil && path != nil) || (existing == nil && script == nil && path == nil) {
            throw MCPError("Specify one of script or script_path.")
        }
        if let path {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue
            else {
                throw MCPError("Script file not found.")
            }
        }
        let manual = args["manual"] as? Bool
        let cron = args["cron"] as? String
        let scheduled = try date(args["scheduled_at"])
        let repeatType = (args["repeat"] as? String).flatMap(RepeatType.init(rawValue:))
        let interval = args["interval"] as? Int
        let unit = (args["unit"] as? String).flatMap(CustomRepeatUnit.init(rawValue:))
        let calendar = scheduled != nil || repeatType != nil || interval != nil || unit != nil
        let onLaunch = args["run_on_launch"] as? Bool
        if (manual == true && (calendar || cron != nil || onLaunch == true)) || (cron != nil && calendar) {
            throw MCPError("Choose manual, cron or calendar scheduling.")
        }
        if let cron { _ = try CronExpression(parsing: cron) }
        if let interval, interval <= 0 { throw MCPError("Expected a positive interval.") }
        if interval != nil || unit != nil || repeatType == .custom {
            let component = (unit ?? existing?.customIntervalUnit ?? .day).calendarComponent
            let step = interval ?? existing?.customIntervalValue ?? 1
            let start = scheduled ?? existing?.scheduledDate ?? Date()
            // Calendar arithmetic may wrap an out-of-range component. Do not save
            // a repeat that fails to advance or can't be returned as an ISO timestamp.
            let cal = existing?.scheduleCalendar ?? Calendar.current
            guard let next = cal.date(byAdding: component, value: step, to: start), next > start,
                let roundTrip = try? date(next.ISO8601Format()), abs(next.timeIntervalSince(roundTrip)) < 1
            else {
                throw MCPError("Interval exceeds calendar range.")
            }
        }
        if let zone = args["time_zone"] as? String, !zone.isEmpty, TimeZone(identifier: zone) == nil {
            throw MCPError("Unknown time zone.")
        }
        if let timeout = args["timeout_seconds"] as? Int, timeout > Int.max - 3 {
            throw MCPError("Timeout exceeds timer range.")
        }
        // Never roll back an editor change or a running log with our own transaction.
        if context.hasChanges { try context.save() }
        let task = existing ?? ScheduledTask(repeatType: .never)
        let oldEnabled = task.isEnabled
        if let name { task.name = name }
        if script != nil || path != nil {
            task.scriptBody = script ?? ""
            task.scriptFilePath = path
            task.shortcutName = nil
        }
        if let cwd = args["cwd"] as? String {
            task.workingDirectory = cwd.isEmpty ? nil : TaskEditorView.normalizePath(cwd)
        }
        if let shell = args["shell"] as? String { task.shell = shell }
        if let timeout = args["timeout_seconds"] as? Int { task.timeoutSeconds = timeout }
        if let enabled = args["enabled"] as? Bool { task.isEnabled = enabled }
        if let missed = args["run_missed"] as? Bool { task.runMissedExecution = missed }
        if let zone = args["time_zone"] as? String { task.timeZoneIdentifier = zone.isEmpty ? nil : zone }
        if let manual {
            task.isManualOnly = manual
        } else if cron != nil || calendar || onLaunch == true {
            task.isManualOnly = false
        } else if existing == nil {
            task.isManualOnly = true
        }
        if let onLaunch { task.runOnLaunch = onLaunch }
        if task.isManualOnly { task.runOnLaunch = false }
        if let cron {
            task.schedule = .cron
            task.cronExpression = cron
        } else if calendar {
            task.schedule = .interval
            task.intervalSeconds = nil
            task.cronExpression = nil
            if let scheduled {
                task.scheduledDate = scheduled
                task.hasTime = true
                task.hasDate = true
            }
            if let repeatType {
                task.repeatType = repeatType
            } else if interval != nil || unit != nil {
                task.repeatType = .custom
            }
            if let interval { task.customIntervalValue = interval }
            if let unit { task.customIntervalUnit = unit }
        }
        task.updatedAt = Date()
        if existing == nil || oldEnabled != task.isEnabled || manual != nil || cron != nil || calendar
            || args["time_zone"] != nil
        {
            task.nextRunAt = task.isEnabled ? scheduler.computeNextRunDate(for: task) : nil
        }
        if existing == nil { context.insert(task) }
        do { try context.save() } catch {
            context.rollback()
            throw error
        }
        scheduler.rebuildSchedule()
        return [
            "id": task.id.uuidString, "enabled": task.isEnabled,
            "next_run_at": task.nextRunAt?.ISO8601Format() as Any? ?? NSNull(),
        ]
    }

    private func control(_ action: MCPTool, task: ScheduledTask) throws -> Object {
        let id = task.id
        let running = scheduler.runningTaskIDs.contains(id)
        if let reserved = pending[id] {
            if action == .stop {
                pending.removeValue(forKey: id)
                return ["status": "stop_requested", "execution_id": reserved.uuidString]
            }
            return ["status": "pending", "execution_id": reserved.uuidString]
        }
        if running && action == .run {
            var result: Object = ["status": "already_running"]
            result["execution_id"] = executor.activeExecutionID(for: id)?.uuidString
            return result
        }
        if !running && action == .stop { return ["status": "not_running"] }
        if running {
            guard let current = executor.activeExecutionID(for: id) else {
                throw MCPError("Task is starting or finishing. Check get_status before retrying.")
            }
            executor.cancel(taskId: id, escalateAfterGrace: true)
            if action == .stop {
                return ["status": "stop_requested", "execution_id": current.uuidString]
            }
        }
        let execution = UUID()
        let grant = grantID
        let mayStart: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.access.enabled && self.access.run && self.grantID == grant
        }
        pending[id] = execution
        Task { @MainActor in
            while self.pending[id] == execution && mayStart() && self.scheduler.runningTaskIDs.contains(id) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let reserved = self.pending[id] == execution
            if reserved { self.pending.removeValue(forKey: id) }
            guard task.modelContext != nil else { return }
            guard reserved && mayStart() else {
                // Cancellation before execute() also needs a terminal, queryable ID.
                let log = ExecutionLog(task: task, triggeredBy: .manual)
                log.id = execution
                log.status = .cancelled
                log.finishedAt = log.startedAt
                log.durationMs = 0
                self.context.insert(log)
                task.executionCount += 1
                do { try self.context.save() } catch { NSLog("MCP cancellation save failed: \(error)") }
                return
            }
            await self.executor.execute(
                task: task, modelContext: self.context, executionID: execution,
                mayStart: mayStart)
        }
        return ["status": "accepted", "execution_id": execution.uuidString]
    }
}
