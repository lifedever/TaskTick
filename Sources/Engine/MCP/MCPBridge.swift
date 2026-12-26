import Foundation
import SwiftData
import TaskTickCore

// A per-application Mach port, scheduled on the main run loop. Unlike distributed
// notifications it returns the actual write result without broadcasting scripts or logs.
private func receiveMCP(
    _ port: CFMessagePort?, _ message: Int32, _ data: CFData?,
    _ context: UnsafeMutableRawPointer?
) -> Unmanaged<CFData>? {
    guard let data, let context else { return nil }
    let input = data as Data
    let bridge = Unmanaged<MCPBridge>.fromOpaque(context).takeUnretainedValue()
    let response = MainActor.assumeIsolated { bridge.reply(input) }
    return Unmanaged.passRetained(response as CFData)
}

@MainActor
final class MCPBridge: ObservableObject {
    static let shared = MCPBridge()
    @Published private(set) var access: MCPAccess
    private let domain: String
    init(domain: String = BundleContext.bundleID) {
        self.domain = domain
        access = .current(for: domain)
    }
    @Published var problem: String?
    private var port: CFMessagePort?
    private var service: MCPTaskService?

    func configure(container: ModelContainer) {
        service = MCPTaskService(context: container.mainContext, access: access)
        if access.enabled {
            do { try start() } catch { problem = error.localizedDescription }
        }
    }

    private func start() throws {
        guard port == nil else { return }
        let name = MCPAccess.portName(for: domain)
        var context = CFMessagePortContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { raw in
                guard let raw else { return nil }
                _ = Unmanaged<MCPBridge>.fromOpaque(raw).retain()
                return raw
            },
            release: { raw in
                if let raw { Unmanaged<MCPBridge>.fromOpaque(raw).release() }
            }, copyDescription: nil)
        guard let local = CFMessagePortCreateLocal(nil, name as CFString, receiveMCP, &context, nil),
            let source = CFMessagePortCreateRunLoopSource(nil, local, 0)
        else {
            throw MCPError("Could not open \(name)")
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        port = local
    }

    func apply(_ next: MCPAccess) {
        do {
            if next.enabled { try start() }
            try next.save(for: domain)
            service?.access = next
            access = next
            problem = nil
        } catch { problem = error.localizedDescription }
        if !access.enabled {
            if let port { CFMessagePortInvalidate(port) }
            port = nil
        }
    }

    fileprivate func reply(_ data: Data) -> Data {
        do {
            guard let service, !TaskTickApp._needsRecovery,
                let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let name = request["tool"] as? String, let tool = MCPTool(rawValue: name),
                let args = request["arguments"] as? [String: Any]
            else {
                throw MCPError("TaskTick store unavailable or request malformed.")
            }
            let result = try service.call(tool, args)
            return try JSONSerialization.data(withJSONObject: result)
        } catch {
            return (try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])) ?? Data()
        }
    }
}
