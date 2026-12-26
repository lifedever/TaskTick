import ArgumentParser
import Foundation
import TaskTickCore

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Serve MCP tools over stdio.")

    func run() async throws {
        // readLine and Mach request/reply block. Keep them off the cooperative pool.
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                while let line = readLine() {
                    autoreleasepool {
                        if let output = MCPServer.reply(
                            Data(line.utf8), access: .current(), call: MCPServer.forward)
                        {
                            FileHandle.standardOutput.write(output + Data([10]))
                        }
                    }
                }
                continuation.resume()
            }
        }
    }
}

enum MCPServer {
    typealias Object = [String: Any]
    static func reply(_ bytes: Data, access: MCPAccess, call: (MCPTool, Object) throws -> Object) -> Data? {
        var id: Any = NSNull()
        func response(_ key: String, _ body: Object) -> Data? {
            try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, key: body])
        }
        func error(_ code: Int, _ message: String) -> Data? {
            response("error", ["code": code, "message": message])
        }
        guard let json = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed) else {
            return error(-32700, "Parse error")
        }
        guard let request = json as? Object, request["jsonrpc"] as? String == "2.0",
            let method = request["method"] as? String
        else { return error(-32600, "Invalid request") }
        guard let requestID = request["id"] else { return nil }  // Never act on a notification.
        guard
            requestID is String
                || (requestID is Int && CFGetTypeID(requestID as CFTypeRef) != CFBooleanGetTypeID())
        else {
            return error(-32600, "Invalid id")
        }
        id = requestID
        let params = request["params"] as? Object ?? [:]
        let modern = (params["_meta"] as? Object)?["io.modelcontextprotocol/protocolVersion"] != nil
        let info = [
            "name": "tasktick",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1",
        ]
        let capabilities = ["tools": ["listChanged": false]]
        func result(_ object: Object) -> Data? {
            var fields = object
            if modern || method == "server/discover" { fields["resultType"] = "complete" }
            return response("result", fields)
        }
        switch method {
        case "initialize":
            let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            let version = params["protocolVersion"] as? String ?? ""
            return result([
                "protocolVersion": legacy.contains(version) ? version : legacy[0],
                "capabilities": capabilities, "serverInfo": info,
            ])
        case "server/discover":
            return result([
                "supportedVersions": ["2026-07-28"], "capabilities": capabilities,
                "_meta": ["io.modelcontextprotocol/serverInfo": info],
            ])
        case "ping": return result([:])
        case "tools/list": return result(["tools": access.tools.map(\.descriptor)])
        case "tools/call":
            guard let name = params["name"] as? String, let tool = MCPTool(rawValue: name),
                let arguments = (params["arguments"] ?? Object()) as? Object
            else { return error(-32602, "Invalid tool or arguments") }
            do {
                guard access.tools.contains(tool) else {
                    throw MCPError("Access denied. Check TaskTick → Settings → MCP.")
                }
                try tool.validate(arguments)
                let payload = try call(tool, arguments)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                return result(["content": [["type": "text", "text": text]], "isError": false])
            } catch {
                return result([
                    "content": [["type": "text", "text": error.localizedDescription]], "isError": true,
                ])
            }
        default: return error(-32601, "Method not found")
        }
    }

    /// Send one request only. A timeout is not proof that a write didn't happen.
    static func forward(_ tool: MCPTool, arguments: Object) throws -> Object {
        let name = MCPAccess.portName() as CFString
        var port = CFMessagePortCreateRemote(nil, name)
        if port == nil {
            guard var app = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
                throw MCPError("Launch TaskTick first.")
            }
            for _ in app.pathComponents {
                if app.pathExtension == "app" { break }
                app.deleteLastPathComponent()
            }
            guard app.pathExtension == "app", Bundle(url: app)?.bundleIdentifier == BundleContext.bundleID else {
                throw MCPError("Launch TaskTick first.")
            }
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launch.arguments = ["-gj", app.path]
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.standardError
            try launch.run()
            launch.waitUntilExit()
            guard launch.terminationStatus == 0 else { throw MCPError("Could not open TaskTick.") }
            let deadline = Date().addingTimeInterval(10)
            while port == nil && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
                port = CFMessagePortCreateRemote(nil, name)
            }
        }
        guard let port else { throw MCPError("TaskTick did not become ready in 10 seconds.") }
        let input = try JSONSerialization.data(withJSONObject: ["tool": tool.rawValue, "arguments": arguments])
        var output: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            port, 1, input as CFData, 5, 20, CFRunLoopMode.defaultMode.rawValue, &output)
        guard status == kCFMessagePortSuccess, let data = output?.takeRetainedValue(),
            let object = try JSONSerialization.jsonObject(with: data as Data) as? Object
        else {
            throw MCPError("TaskTick did not confirm the result. Check the task before retrying.")
        }
        if let message = object["error"] as? String { throw MCPError(message) }
        return object
    }
}
