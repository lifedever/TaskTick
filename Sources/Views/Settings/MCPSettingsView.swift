import SwiftUI
import TaskTickCore

private enum MCPPanel: Identifiable {
    case manual
    case configure(MCPClient, remove: Bool)
    var id: String {
        switch self {
        case .manual: "manual"
        case .configure(let client, _): client.id
        }
    }
}

struct MCPSettingsView: View {
    @ObservedObject private var bridge = MCPBridge.shared
    @State private var states: [MCPClient: MCPClientConfig.State] = [:]
    @State private var issues: [MCPClient: String] = [:]
    @State private var panel: MCPPanel?

    private var access: MCPAccess { bridge.access }
    private var hint: String {
        if access.enabled { return L10n.tr("mcp.on") }
        guard access.configuredBefore else { return L10n.tr("mcp.off") }
        let grants = [(access.read, "read"), (access.edit, "edit"), (access.run, "run")]
            .filter { $0.0 }.map { L10n.tr("mcp." + $0.1) }
        return grants.isEmpty ? L10n.tr("mcp.none") : L10n.tr("mcp.restore", grants.formatted(.list(type: .and)))
    }

    private func binding(_ key: WritableKeyPath<MCPAccess, Bool>) -> Binding<Bool> {
        Binding {
            access.enabled && access[keyPath: key]
        } set: { value in
            var next = bridge.access
            next[keyPath: key] = value
            next.configuredBefore = true
            bridge.apply(next)
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: binding(\.enabled)) {
                    HStack(spacing: 12) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.title2).foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.tr("mcp.enable")).fontWeight(.semibold)
                            Text(hint).font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
                if let error = bridge.problem { Text(error).foregroundStyle(.red) }
            }
            Section {
                grant("read", "eye", \.read)
                grant("edit", "square.and.pencil", \.edit)
                grant("run", "play", \.run)
            } header: {
                HStack {
                    Text(L10n.tr("mcp.permissions"))
                    Spacer()
                    Text(access.enabled ? L10n.tr("mcp.count", access.tools.count) : L10n.tr("mcp.disabled"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(MCPClient.allCases) { client in row(client) }
            } header: {
                HStack {
                    Text(L10n.tr("mcp.clients"))
                    Spacer()
                    Button(L10n.tr("mcp.manual")) { panel = .manual }
                        .buttonStyle(.link).disabled(!access.enabled)
                }
            } footer: {
                Text(
                    L10n.tr(
                        access.enabled
                            ? "mcp.reload"
                            : states.values.contains(where: { $0 == .managed || $0 == .external })
                                ? "mcp.retained" : "mcp.choose"))
            }
        }
        .toggleStyle(.switch)
        .formStyle(.grouped)
        .groupedFormSizing(minHeight: 530)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reload()
        }
        .sheet(item: $panel) { selection in
            MCPConfigSheet(panel: selection) { reload() }
        }
    }

    private func grant(_ key: String, _ symbol: String, _ path: WritableKeyPath<MCPAccess, Bool>) -> some View {
        Toggle(isOn: binding(path)) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 22)
                    .foregroundStyle(access.enabled && access[keyPath: path] ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("mcp." + key))
                    Text(L10n.tr("mcp." + key + ".hint")).font(.callout).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 2)
        }.disabled(!access.enabled)
    }

    private func row(_ client: MCPClient) -> some View {
        let state = states[client]
        let installed = state == .managed || state == .external
        return HStack(spacing: 12) {
            if let url = MCPAccess.resources.url(forResource: "provider-\(client)", withExtension: "svg"),
                let icon = NSImage(contentsOf: url)
            {
                Image(nsImage: icon).renderingMode(client == .claude ? .original : .template)
                    .resizable().scaledToFit().frame(width: 21, height: 21)
            }
            Text(client.rawValue)
            Spacer()
            if let problem = issues[client] {
                Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if state == .conflict {
                Text(L10n.tr("mcp.conflict")).font(.callout).foregroundStyle(.secondary)
            } else if installed {
                Text(L10n.tr("mcp.installed")).font(.callout).foregroundStyle(
                    access.enabled ? Color.green : Color.secondary)
            }
            if state == .managed || state == .absent {
                Button(L10n.tr(installed ? "mcp.remove.prompt" : "mcp.setup")) {
                    panel = .configure(client, remove: installed)
                }.disabled(!access.enabled && !installed)
            }
        }.padding(.vertical, 2)
    }

    private func reload() {
        for client in MCPClient.allCases {
            do {
                states[client] = try MCPClientConfig(client).state()
                issues[client] = nil
            } catch {
                states[client] = nil
                issues[client] = L10n.tr("mcp.invalid", "~/" + client.path)
            }
        }
    }
}

private struct MCPConfigSheet: View {
    let panel: MCPPanel
    let reload: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var format: MCPClient = .cursor
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch panel {
            case .manual:
                Picker(L10n.tr("mcp.format"), selection: $format) {
                    Text(verbatim: "JSON").tag(MCPClient.cursor)
                    Text(verbatim: "TOML").tag(MCPClient.codex)
                }.pickerStyle(.segmented)
                let config = MCPClientConfig(format)
                preview(config)
                HStack {
                    Button(L10n.tr("task.detail.last_output.copy")) {
                        do {
                            let text = try config.snippet()
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        } catch { self.error = error.localizedDescription }
                    }
                    Spacer()
                    Button(L10n.tr("settings.push.done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            case .configure(let client, let remove):
                let config = MCPClientConfig(client)
                Text(L10n.tr(remove ? "mcp.remove.title" : "mcp.add.title", client.rawValue)).font(.headline)
                Text(L10n.tr(remove ? "mcp.remove.hint" : "mcp.add.hint", "~/" + client.path))
                    .foregroundStyle(.secondary)
                if !remove { preview(config) }
                HStack {
                    Spacer()
                    Button(L10n.tr("editor.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(L10n.tr(remove ? "mcp.remove" : "mcp.add")) {
                        do {
                            try config.apply(remove: remove)
                            reload()
                            dismiss()
                        } catch {
                            self.error = error.localizedDescription
                            reload()
                        }
                    }.keyboardShortcut(.defaultAction)
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(22).frame(width: 550)
    }

    @ViewBuilder private func preview(_ config: MCPClientConfig) -> some View {
        if let text = try? config.snippet() {
            Text(verbatim: text).font(.system(.callout, design: .monospaced))
                .textSelection(.enabled).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        } else {
            Text(L10n.tr("mcp.conflict")).foregroundStyle(.red)
        }
    }
}
