import Foundation
import TaskTickCore
import XCTest

@testable import tasktick

final class MCPProtocolTests: XCTestCase {
    typealias Object = [String: Any]
    private func send(_ method: String, _ params: Object = [:], _ access: MCPAccess = .init()) throws -> Object {
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": "req", "method": method, "params": params,
        ])
        let answer = try XCTUnwrap(MCPServer.reply(data, access: access) { tool, _ in ["called": tool.rawValue] })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: answer) as? Object)
        XCTAssertEqual(object["id"] as? String, "req")
        return try XCTUnwrap(object["result"] as? Object)
    }

    func testDiscoveryAndRevocation() throws {
        XCTAssertEqual(
            try send("initialize", ["protocolVersion": "2025-03-26"])["protocolVersion"] as? String, "2025-03-26")
        XCTAssertEqual(try send("server/discover")["resultType"] as? String, "complete")
        var access = MCPAccess()
        let call: Object = ["name": "list_tasks"]
        for (enabled, count) in [(false, 0), (true, 4), (false, 0)] {
            access.enabled = enabled
            XCTAssertEqual((try send("tools/list", [:], access)["tools"] as? [Object])?.count, count)
            XCTAssertEqual(try send("tools/call", call, access)["isError"] as? Bool, !enabled)
        }
    }

    func testAdvertisedLogLimitAndUnlimitedTimeout() throws {
        func field(_ tool: MCPTool, _ name: String) throws -> Object {
            let schema = try XCTUnwrap(tool.descriptor["inputSchema"] as? Object)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Object])
            return try XCTUnwrap(properties[name])
        }
        let limit = try field(.logs, "limit")
        XCTAssertEqual(limit["maximum"] as? Int, 200)
        XCTAssertEqual(limit["default"] as? Int, 20)
        XCTAssertTrue((MCPTool.logs.descriptor["description"] as? String)?.contains("200") == true)
        for tool in [MCPTool.create, .update] {
            let description = try XCTUnwrap(field(tool, "timeout_seconds")["description"] as? String)
            XCTAssertTrue(description.contains("≤ 0") && description.contains("unlimited"))
        }
    }

    func testGrantsAndWrongTypes() throws {
        var access = MCPAccess()
        access.enabled = true
        access.read = false
        access.edit = true
        XCTAssertEqual(Set(access.tools), [.create, .update, .enable])
        access.run = true
        access.read = true
        XCTAssertEqual((try send("tools/list", [:], access)["tools"] as? [Object])?.count, 10)
        for bad in [0, 1, "yes", NSNull()] as [Any] {
            let call: Object = [
                "name": "set_task_enabled", "arguments": ["id": UUID().uuidString, "enabled": bad],
            ]
            XCTAssertEqual(try send("tools/call", call, access)["isError"] as? Bool, true)
        }
        XCTAssertThrowsError(try MCPTool.logs.validate(["limit": true]))
    }

    func testNoSideEffectsForInvalidRequestsAndNotifications() throws {
        let note = Data(#"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"list_tasks"}}"#.utf8)
        var access = MCPAccess()
        access.enabled = true
        XCTAssertNil(
            MCPServer.reply(note, access: access) { _, _ in
                XCTFail()
                return [:]
            })
        let error = try XCTUnwrap(
            MCPServer.reply(Data("{".utf8), access: access) { _, _ in
                XCTFail()
                return [:]
            })
        XCTAssertTrue(String(decoding: error, as: UTF8.self).contains("-32700"))
    }
}
