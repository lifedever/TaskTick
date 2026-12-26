import Foundation
import TOMLDecoder
import TaskTickCore

enum MCPClient: String, CaseIterable, Identifiable {
    case codex = "Codex"
    case claude = "Claude Code"
    case cursor = "Cursor"
    var id: String { rawValue }
    var path: String {
        switch self {
        case .codex: ".codex/config.toml"
        case .claude: ".claude.json"
        case .cursor: ".cursor/mcp.json"
        }
    }
}

/// Resolve the command inside the running bundle, independent of PATH and the CLI symlink.
struct MCPClientConfig {
    enum State: Equatable { case absent, managed, external, conflict }
    let client: MCPClient
    let file: URL
    let command: String
    let key: String
    let defaults: UserDefaults

    init(
        _ client: MCPClient, home: URL = FileManager.default.homeDirectoryForCurrentUser,
        app: URL = Bundle.main.bundleURL, dev: Bool = BundleContext.isDev, defaults: UserDefaults = .standard
    ) {
        self.client = client
        self.defaults = defaults
        file = home.appendingPathComponent(client.path).resolvingSymlinksInPath()
        key = dev ? "tasktick-dev" : "tasktick"
        command = app.appendingPathComponent(dev ? "Contents/MacOS/tasktick-dev" : "Contents/cli/tasktick").path
    }

    private var receipt: String { "mcp.managed.\(key).\(file.path)" }
    private var entry: [String: Any] { ["command": command, "args": ["mcp"]] }
    private var toml: String {
        // JSON and TOML basic strings share escapes except for solidus.
        let quoted = try? JSONSerialization.data(
            withJSONObject: command, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return """
            [mcp_servers.\(key)]
            command = \(String(decoding:quoted ?? Data(),as:UTF8.self))
            args = ["mcp"]
            """
    }

    private func json(_ object: [String: Any]) throws -> String {
        String(
            decoding: try JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
            as: UTF8.self)
    }

    func snippet() throws -> String {
        if client == .codex { return toml }
        return try json(["mcpServers": [key: entry]])
    }

    private func content() throws -> String? {
        do { return try String(contentsOf: file, encoding: .utf8) } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func parseJSON(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            object["mcpServers"] == nil || object["mcpServers"] is [String: Any]
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    func state() throws -> State { try state(content()) }

    private func state(_ text: String?) throws -> State {
        guard let text else { return .absent }
        let managed = defaults.string(forKey: receipt) == command
        if client == .codex {
            let table = try TOMLTable(source: text)
            guard table.contains(key: "mcp_servers") else { return .absent }
            let servers = try table.table(forKey: "mcp_servers")
            guard servers.contains(key: key) else { return .absent }
            let server = try servers.table(forKey: key)
            guard server.contains(key: "command"), server.contains(key: "args") else { return .conflict }
            let args = try server.array(forKey: "args")
            guard try server.string(forKey: "command") == command, args.count == 1,
                try args.string(atIndex: 0) == "mcp"
            else { return .conflict }
            return managed && server.keys.count == 2 && text.contains("\n" + toml + "\n") ? .managed : .external
        }
        let root = try parseJSON(text)
        guard let servers = root["mcpServers"] as? [String: Any], let item = servers[key] else { return .absent }
        guard let server = item as? [String: Any], server["command"] as? String == command,
            server["args"] as? [String] == ["mcp"]
        else { return .conflict }
        return managed && server.count == 2 ? .managed : .external
    }

    /// Never replace someone else's entry. Verify the parsed outcome before replacing
    /// the file, including when a TOML block has been reformatted or extended.
    func apply(remove: Bool) throws {
        let old = try content()
        guard try state(old) == (remove ? .managed : .absent) else {
            throw MCPError(L10n.tr("mcp.conflict"))
        }
        let updated: String
        if client == .codex {
            let block = "\n" + toml + "\n"
            let text = old ?? ""
            if remove {
                guard text.components(separatedBy: block).count == 2 else {
                    throw MCPError(L10n.tr("mcp.conflict"))
                }
                updated = text.replacingOccurrences(of: block, with: "\n")
            } else {
                updated = text + block
            }
        } else {
            var root = try parseJSON(old ?? "{}")
            var servers = root["mcpServers"] as? [String: Any] ?? [:]
            if remove { servers.removeValue(forKey: key) } else { servers[key] = entry }
            root["mcpServers"] = servers
            updated = try json(root) + "\n"
        }
        let after = try state(updated)
        guard remove ? after == .absent : (after == .external || after == .managed) else {
            throw MCPError(L10n.tr("mcp.conflict"))
        }
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard try content() == old else { throw MCPError(L10n.tr("mcp.changed")) }
        if old == nil {
            // An exclusive link publishes the complete, private file only if no
            // other writer created the destination after the preview.
            let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try Data(updated.utf8).write(to: temp, options: .withoutOverwriting)
            defer { try? fm.removeItem(at: temp) }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            try fm.linkItem(at: temp, to: file)
        } else {
            try Data(updated.utf8).write(to: file, options: .atomic)
        }
        if remove { defaults.removeObject(forKey: receipt) } else { defaults.set(command, forKey: receipt) }
    }
}
