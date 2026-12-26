import AppKit
import Foundation
import SwiftData
import TaskTickCore
import Testing

@testable import TaskTickApp

private final class BundleAnchor: NSObject {}

@MainActor
struct MCPTransportTests {
    typealias Object = [String: Any]

    @Test func resources() throws {
        #expect(
            NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: nil)
                != nil)
        for client in MCPClient.allCases {
            let url = try #require(
                MCPAccess.resources.url(forResource: "provider-\(client)", withExtension: "svg"))
            #expect(NSImage(contentsOf: url) != nil)
        }
    }

    // Run the real stdio executable through a symlink. A disposable bundle ID
    // isolates preferences, the Mach port and the app launch path from installed apps.
    @Test func liveSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let domain = "com.lifedever.TaskTick.test.\(UUID().uuidString).dev"
        let contents = dir.appendingPathComponent("Isolated.app/Contents")
        let cli = contents.appendingPathComponent("MacOS/tasktick-dev")
        let link = dir.appendingPathComponent("link")
        let fm = FileManager.default
        try fm.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let original = Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent(
            "tasktick")
        try fm.copyItem(at: original, to: cli)
        try fm.createSymbolicLink(at: link, withDestinationURL: cli)
        let plist = [
            "CFBundleIdentifier": domain, "CFBundleExecutable": "tasktick-dev", "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
            to: contents.appendingPathComponent("Info.plist"))

        let bridge = MCPBridge(domain: domain)
        let container = try ModelContainer(
            for: ScheduledTask.self, ExecutionLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        bridge.configure(container: container)
        defer {
            bridge.apply(.init())
            CFPreferencesSetAppValue(MCPAccess.key as CFString, nil, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = link
        process.arguments = ["mcp"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            timeout.cancel()
        }

        func request(_ method: String, params: Object = [:]) async throws -> Object {
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
            ])
            try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
            let reader = output.fileHandleForReading
            let reply = try await Task.detached {
                var bytes = Data()
                while !bytes.contains(10) {
                    let chunk = reader.availableData
                    guard !chunk.isEmpty else { throw MCPError("stdio exited") }
                    bytes.append(chunk)
                }
                return bytes
            }.value
            let object = try JSONSerialization.jsonObject(with: reply) as? Object
            return try #require(object?["result"] as? Object)
        }
        func count() async throws -> Int? {
            let result = try await request("tools/list")
            return (result["tools"] as? [Object])?.count
        }
        #expect(try await count() == 0)
        var grants = MCPAccess()
        grants.enabled = true
        bridge.apply(grants)
        try #require(bridge.problem == nil)
        try #require(try await count() == 4)
        let create: Object = [
            "name": "create_task", "arguments": ["name": "Isolated", "script": "echo ok", "enabled": false],
        ]
        let denied = try await request("tools/call", params: create)
        #expect(denied["isError"] as? Bool == true)
        grants.edit = true
        bridge.apply(grants)
        let saved = try await request("tools/call", params: create)
        #expect(saved["isError"] as? Bool == false)
        let list = try await request("tools/call", params: ["name": "list_tasks"])
        #expect(((list["content"] as? [Object])?.first?["text"] as? String)?.contains("Isolated") == true)
        grants.enabled = false
        bridge.apply(grants)
        #expect(try await count() == 0)
        let blocked = try await request("tools/call", params: create)
        #expect(blocked["isError"] as? Bool == true)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<ScheduledTask>()) == 1)
        #expect(MCPAccess.current(for: domain) == grants)
    }
}
