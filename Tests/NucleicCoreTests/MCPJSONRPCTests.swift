import Foundation
import Testing

@testable import NucleicCore

@Suite struct MCPJSONRPCTests {
    @Test func requestRoundTripWithIntegerID() throws {
        let original = MCPJSONRPCMessage.request(
            MCPJSONRPCRequest(id: .integer(7), method: "tools/list", params: ["cursor": "next"]))
        let decoded = try MCPJSONRPCMessage(data: original.encodedData())
        #expect(decoded == original)
        #expect(decoded.jsonValue["jsonrpc"]?.stringValue == "2.0")
    }

    @Test func requestRoundTripWithStringID() throws {
        let original = MCPJSONRPCMessage.request(
            MCPJSONRPCRequest(id: .string("request-a"), method: "ping"))
        #expect(try MCPJSONRPCMessage(data: original.encodedData()) == original)
    }

    @Test func notificationHasNoID() throws {
        let original = MCPJSONRPCMessage.notification(
            MCPJSONRPCNotification(method: "notifications/initialized"))
        let decoded = try MCPJSONRPCMessage(data: original.encodedData())
        #expect(decoded == original)
        #expect(decoded.jsonValue["id"] == nil)
    }

    @Test func resultAndErrorDecode() throws {
        let result = try MCPJSONRPCMessage(jsonValue: [
            "jsonrpc": "2.0", "id": 1, "result": ["ok": true],
        ])
        #expect(result == .response(MCPJSONRPCResponse(id: .integer(1), result: ["ok": true])))

        let error = try MCPJSONRPCMessage(jsonValue: [
            "jsonrpc": "2.0",
            "id": "abc",
            "error": ["code": -32001, "message": "nope", "data": ["retry": false]],
        ])
        #expect(error == .response(MCPJSONRPCResponse(
            id: .string("abc"),
            error: MCPJSONRPCErrorObject(
                code: -32001, message: "nope", data: ["retry": false]))))
    }

    @Test func rejectsInvalidIDAndAmbiguousResponse() {
        #expect(throws: MCPClientError.self) {
            try MCPJSONRPCMessage(jsonValue: [
                "jsonrpc": "2.0", "id": true, "method": "ping",
            ])
        }
        #expect(throws: MCPClientError.self) {
            try MCPJSONRPCMessage(jsonValue: [
                "jsonrpc": "2.0", "id": 1, "result": [:],
                "error": ["code": -1, "message": "bad"],
            ])
        }
    }

    @Test func allocatorIsMonotonic() async {
        let allocator = MCPJSONRPCIDAllocator(startingAt: 41)
        #expect(await allocator.allocate() == .integer(41))
        #expect(await allocator.allocate() == .integer(42))
    }
}
