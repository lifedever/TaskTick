import Foundation
import TaskTickCore
import Testing

@testable import TaskTickApp

@Suite("MCP client configuration")
struct MCPClientConfigTests {
    @Test(arguments: MCPClient.allCases)
    func roundTrip(_ client: MCPClient) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let app = home.appendingPathComponent("TaskTick 测试.app")
        let config = MCPClientConfig(client, home: home, app: app, dev: false)
        let dev = MCPClientConfig(client, home: home, app: app, dev: true)
        let before =
            client == .codex
            ? "# original\n[mcp_servers.keep]\ncommand = 'unchanged'"
            : #"{"mcpServers":{"keep":{"command":"unchanged"}},"theme":"dark"}"#
        try FileManager.default.createDirectory(
            at: config.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try before.write(to: config.file, atomically: true, encoding: .utf8)
        #expect(try config.state() == .absent)
        _ = try config.snippet()
        #expect(try String(contentsOf: config.file, encoding: .utf8) == before)
        try config.apply(remove: false)
        #expect(try config.state() == .managed)
        #expect(try dev.state() == .absent)
        #expect(throws: (any Error).self) { try config.apply(remove: false) }
        try dev.apply(remove: false)
        #expect(try dev.state() == .managed)
        try config.apply(remove: true)
        #expect(try config.state() == .absent)
        #expect(try dev.state() == .managed)
        try dev.apply(remove: true)
        let final = try String(contentsOf: config.file, encoding: .utf8)
        #expect(final.contains("unchanged"))
        #expect(!final.contains("tasktick"))
        #expect(final.contains(client == .codex ? "# original" : "dark"))
    }

    @Test(arguments: MCPClient.allCases)
    func conflict(_ client: MCPClient) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = MCPClientConfig(
            client, home: home, app: home.appendingPathComponent("TaskTick.app"), dev: false)
        try config.apply(remove: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: config.file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        try config.apply(remove: true)
        for contents in [
            try config.snippet(), try config.snippet().replacingOccurrences(of: "TaskTick", with: "AnotherApp"),
            "[broken",
        ] {
            try contents.write(to: config.file, atomically: true, encoding: .utf8)
            #expect(throws: (any Error).self) { try config.apply(remove: false) }
            #expect(throws: (any Error).self) { try config.apply(remove: true) }
            #expect(try String(contentsOf: config.file, encoding: .utf8) == contents)
        }
    }
}
