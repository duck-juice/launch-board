import XCTest
import Darwin
@testable import LaunchBoardCore

/// Tool provider that echoes its arguments, for protocol tests independent of Launch Board data.
final class EchoTools: MCPToolProvider {
    var calls: [String] = []
    var definitions: [MCPToolDefinition] { [MCPToolDefinition(name: "echo", title: "Echo", description: "test", inputSchema: ["type": "object"], readOnly: true)] }
    func call(_ name: String, arguments: [String: JSONValue]) -> MCPToolResult? {
        guard name == "echo" else { return nil }
        calls.append(name)
        return MCPToolResult(summary: "echo", data: .object(arguments))
    }
}

final class MCPServerTests: XCTestCase {
    func send(_ server: MCPServer, _ text: String) throws -> JSONValue? {
        guard let data = server.handle(Data(text.utf8)) else { return nil }
        XCTAssertFalse(data.contains(0x0A), "a response must fit on one stdio line")
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
    func initialized(_ version: String = "2025-11-25") throws -> MCPServer {
        let server = MCPServer(tools: EchoTools())
        _ = try send(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        XCTAssertNil(try send(server, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        return server
    }

    func testInitializeNegotiatesVersion() throws {
        for (requested, expected) in [("2025-06-18", "2025-06-18"), ("2024-11-05", "2024-11-05"), ("2025-11-25", "2025-11-25"), ("2099-01-01", "2025-11-25"), ("2026-07-28", "2025-11-25")] {
            let server = MCPServer(tools: EchoTools(), version: "9.9.9")
            let response = try XCTUnwrap(send(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(requested)","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#))
            XCTAssertEqual(response["result"]?["protocolVersion"], .string(expected), requested)
            XCTAssertEqual(response["result"]?["serverInfo"]?["name"], "launchboard")
            XCTAssertEqual(response["result"]?["serverInfo"]?["version"], "9.9.9")
            XCTAssertEqual(response["result"]?["capabilities"]?["tools"]?["listChanged"], false)
            XCTAssertNotNil(response["result"]?["instructions"]?.string)
            XCTAssertEqual(server.clientName, "c")
        }
        let server = MCPServer(tools: EchoTools())
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)?["error"]?["code"], .int(-32602))
        _ = try send(server, #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)?["error"]?["code"], .int(-32600), "second initialize")
    }

    func testRequestsBeforeInitializeAndPing() throws {
        let tools = EchoTools()
        let server = MCPServer(tools: tools)
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)?["result"], .object([:]))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo"}}"#)?["error"]?["code"], .int(-32600))
        XCTAssertTrue(tools.calls.isEmpty)
        // A dual-era client probes with server/discover first; a non-modern error makes it fall back to initialize.
        let discover = try XCTUnwrap(send(server, #"{"jsonrpc":"2.0","id":"d","method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#))
        XCTAssertEqual(discover["error"]?["code"], .int(-32601))
        XCTAssertEqual(discover["id"], "d")
    }

    func testToolsListAndCall() throws {
        let server = try initialized("2025-06-18")
        let list = try XCTUnwrap(send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#))
        XCTAssertEqual(list["result"]?["tools"]?.array?.first?["name"], "echo")
        XCTAssertEqual(list["result"]?["tools"]?.array?.first?["annotations"]?["readOnlyHint"], true)
        let call = try XCTUnwrap(send(server, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{"a":1}}}"#))
        XCTAssertEqual(call["id"], .int(7), "integer ids are echoed as integers")
        XCTAssertEqual(call["result"]?["isError"], false)
        XCTAssertEqual(call["result"]?["structuredContent"], ["a": 1])
        let blocks = try XCTUnwrap(call["result"]?["content"]?.array)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(blocks[1]["text"]?.string).utf8)), ["a": 1], "JSON text block mirrors structuredContent")
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"missing"}}"#)?["error"]?["code"], .int(-32602))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"echo","arguments":[1]}}"#)?["error"]?["code"], .int(-32602))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{}}"#)?["error"]?["code"], .int(-32602))

        let legacy = try initialized("2024-11-05")
        let old = try XCTUnwrap(send(legacy, #"{"jsonrpc":"2.0","id":"x","method":"tools/call","params":{"name":"echo","arguments":{}}}"#))
        XCTAssertNil(old["result"]?["structuredContent"], "structuredContent only from 2025-06-18")
        XCTAssertEqual(old["result"]?["content"]?.array?.count, 2)
        XCTAssertEqual(old["id"], "x")
    }

    func testMalformedMessages() throws {
        let server = try initialized()
        XCTAssertEqual(try send(server, "{not json")?["error"]?["code"], .int(-32700))
        XCTAssertEqual(try send(server, "{not json")?["id"], .null)
        XCTAssertEqual(try send(server, #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)?["error"]?["code"], .int(-32600), "batches are not supported")
        XCTAssertEqual(try send(server, #""text""#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"id":1,"method":"ping"}"#)?["error"]?["code"], .int(-32600), "jsonrpc 2.0 required")
        // Codex review #6: without jsonrpc a message is not a valid notification either; it is answered with id null.
        let unnamed = try XCTUnwrap(send(server, #"{"method":"ping"}"#))
        XCTAssertEqual(unnamed["error"]?["code"], .int(-32600)); XCTAssertEqual(unnamed["id"], .null)
        XCTAssertEqual(try send(server, #"{"jsonrpc":"1.0","method":"notifications/initialized"}"#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}"#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":1,"method":"ping","params":[1]}"#)?["error"]?["code"], .int(-32602))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":1}"#)?["error"]?["code"], .int(-32600))
        XCTAssertEqual(try send(server, #"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#)?["error"]?["code"], .int(-32601))
        XCTAssertNil(try send(server, #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#), "notifications get no response")
        XCTAssertNil(try send(server, #"{"jsonrpc":"2.0","method":"unknown/notification"}"#))
        XCTAssertNil(try send(server, #"{"jsonrpc":"2.0","id":5,"result":{}}"#), "client responses are ignored")
        let large = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":""# + String(repeating: "a", count: MCPServer.maxMessageBytes) + #""}}"#
        XCTAssertEqual(try send(server, large)?["error"]?["code"], .int(-32600))
    }

    /// The stdio loop answers an oversized line once, drops it up to its newline and keeps serving the next message.
    func testStdioLoopStaysInSyncAfterOversizedLine() throws {
        var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&input), 0); XCTAssertEqual(pipe(&output), 0)
        let server = try initialized()
        let writeFD = input[1]
        let writer = Thread {
            let big = Data(repeating: 0x61, count: MCPServer.maxMessageBytes * 2 + 10) + Data("\n".utf8)
            let lines = Data(#"{"jsonrpc":"2.0","id":11,"method":"ping"}"#.utf8) + Data("\n".utf8) + big + Data(#"{"jsonrpc":"2.0","id":12,"method":"ping"}"#.utf8)
            _ = MCPStdio.write(lines, to: writeFD)   // write appends a newline after the last message
            close(writeFD)
        }
        writer.start()
        XCTAssertEqual(MCPStdio.run(server: server, input: input[0], output: output[1]), 0)
        close(output[1]); close(input[0])
        let text = String(decoding: FileHandle(fileDescriptor: output[0], closeOnDealloc: true).readDataToEndOfFile(), as: UTF8.self)
        let responses = try text.split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        XCTAssertEqual(responses.map { $0["id"] }, [.int(11), .null, .int(12)])
        XCTAssertEqual(responses[1]["error"]?["code"], .int(-32600))
    }

    func testJSONValueNumbersAndBooleans() throws {
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":1,"b":1.5,"c":true,"d":null,"e":"t"}"#.utf8))
        XCTAssertEqual(decoded["a"], .int(1)); XCTAssertEqual(decoded["b"], .double(1.5)); XCTAssertEqual(decoded["c"], .bool(true))
        XCTAssertEqual(decoded["d"], .null); XCTAssertEqual(decoded["e"], "t")
        XCTAssertEqual(JSONValue.double(2).integer, 2); XCTAssertNil(JSONValue.double(2.5).integer); XCTAssertNil(JSONValue.bool(true).integer)
        XCTAssertEqual(JSONValue.number(.nan), .null, "unknown numbers stay null, never 0")
    }
}
