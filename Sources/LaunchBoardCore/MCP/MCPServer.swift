import Foundation
import Darwin

/// One tool as advertised by `tools/list`.
public struct MCPToolDefinition: Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let inputSchema: JSONValue
    public let readOnly: Bool
    public let destructive: Bool
    public let idempotent: Bool
    /// True when the tool may reach another Mac over SSH.
    public let openWorld: Bool
    public init(name: String, title: String, description: String, inputSchema: JSONValue, readOnly: Bool, destructive: Bool = false, idempotent: Bool = true, openWorld: Bool = false) {
        self.name = name; self.title = title; self.description = description; self.inputSchema = inputSchema
        self.readOnly = readOnly; self.destructive = destructive; self.idempotent = idempotent; self.openWorld = openWorld
    }
    var listing: JSONValue {
        ["name": .string(name), "title": .string(title), "description": .string(description), "inputSchema": inputSchema,
         "annotations": ["title": .string(title), "readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive),
                         "idempotentHint": .bool(idempotent), "openWorldHint": .bool(openWorld)]]
    }
}

/// What a tool returns: a short human summary plus structured data. `isError` marks a tool-level failure the model can read and act on.
public struct MCPToolResult: Sendable, Equatable {
    public var summary: String
    public var data: JSONValue
    public var isError: Bool
    public init(summary: String, data: JSONValue, isError: Bool = false) { self.summary = summary; self.data = data; self.isError = isError }
    public static func failure(_ message: String, code: String, extra: [String: JSONValue] = [:]) -> MCPToolResult {
        var data = extra
        data["error"] = ["code": .string(code), "message": .string(message)]
        return MCPToolResult(summary: message, data: .object(data), isError: true)
    }
}

/// Tool registry used by `MCPServer`. `call` returns nil for an unknown tool name.
public protocol MCPToolProvider: AnyObject {
    var definitions: [MCPToolDefinition] { get }
    func call(_ name: String, arguments: [String: JSONValue]) -> MCPToolResult?
    /// A `tools/call` naming `name` that the protocol layer refused before `call` (bad arguments, not initialized). Default: nothing.
    func rejected(_ name: String, reason: String)
}
public extension MCPToolProvider {
    func rejected(_ name: String, reason: String) {}
}

/// JSON-RPC 2.0 + MCP lifecycle for one stdio session (the initialize-handshake revisions up to 2025-11-25).
/// Requests other than `ping` are refused until `initialize` succeeds. Unknown methods, including the stateless
/// `server/discover` of 2026-07-28, answer -32601 so a dual-era client falls back to `initialize`.
public final class MCPServer {
    /// Newest first. A client asking for one of these gets it back; any other request gets the newest.
    public static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// One message (one stdio line) may not exceed this.
    public static let maxMessageBytes = 1_048_576
    public static let serverName = "launchboard"

    public enum ErrorCode: Int64, Sendable { case parse = -32700, invalidRequest = -32600, methodNotFound = -32601, invalidParams = -32602, internalError = -32603 }

    private let tools: MCPToolProvider
    private let version: String
    private let instructions: String
    public private(set) var negotiatedVersion: String?
    public private(set) var clientInitialized = false
    public private(set) var clientName: String?

    public init(tools: MCPToolProvider, version: String = CollectorAgent.version, instructions: String = MCPServer.defaultInstructions) {
        self.tools = tools; self.version = version; self.instructions = instructions
    }

    public static let defaultInstructions = """
    Launch Board exposes launchd services observed on this Mac and on configured remote Macs (read-only over SSH). \
    Start with list_servers or summarize, then list_services and get_service. Health is not judged yet: a running process is not proof that a service works. \
    Stale or failed observations are reported as such, never as normal. Control tools act only on the current user's own LaunchAgents in ~/Library/LaunchAgents on this Mac \
    and only when the person enabled MCP control in the Launch Board settings; read_log likewise needs the log setting. Remote services can never be controlled. \
    list_my_services, add_my_service and remove_my_service read and edit which of this Mac's services Launch Board shows under '내 서비스' (My Services); \
    they change display only, need no setting, refuse remote services and are recorded like control.
    """

    /// Handles one stdio line. Returns the response line (without the newline) or nil for notifications and client responses.
    public func handle(_ line: Data) -> Data? {
        guard line.count <= Self.maxMessageBytes else { return Self.error(id: .null, .invalidRequest, "메시지가 \(Self.maxMessageBytes)바이트 상한을 넘었습니다.") }
        let message: JSONValue
        do { message = try JSONDecoder().decode(JSONValue.self, from: line) }
        catch { return Self.error(id: .null, .parse, "JSON을 해석하지 못했습니다.") }
        guard case let .object(fields) = message else {
            // Batches were removed in 2025-06-18; a lone array or scalar is not a valid request.
            return Self.error(id: .null, .invalidRequest, "JSON-RPC 요청 객체가 아닙니다(배치는 지원하지 않음).")
        }
        let id = fields["id"]
        if let id, !Self.validID(id) { return Self.error(id: .null, .invalidRequest, "요청 id는 문자열 또는 정수여야 합니다.") }
        // Without "jsonrpc": "2.0" the message is not a valid request or notification, so it is answered (id null when it has none).
        guard fields["jsonrpc"]?.string == "2.0" else { return Self.error(id: id ?? .null, .invalidRequest, "jsonrpc는 \"2.0\"이어야 합니다.") }
        guard let method = fields["method"]?.string else {
            // A response from the client (this server never sends requests) or garbage without an id: nothing to answer.
            if fields["result"] != nil || fields["error"] != nil { return nil }
            return Self.error(id: id ?? .null, .invalidRequest, "method가 없습니다.")
        }
        let params = fields["params"] ?? .null
        if params != .null, params.object == nil { return id.map { Self.error(id: $0, .invalidParams, "params는 객체여야 합니다.") } ?? nil }
        guard let id else { notification(method); return nil }
        let result = respond(method, params: params.object ?? [:])
        switch result {
        case let .success(value): return Self.encode(["jsonrpc": "2.0", "id": id, "result": value])
        case let .failure(failure): return Self.error(id: id, failure.code, failure.message)
        }
    }

    struct Failure: Error { let code: ErrorCode; let message: String }

    private func notification(_ method: String) {
        if method == "notifications/initialized", negotiatedVersion != nil { clientInitialized = true }
        // notifications/cancelled and others: tool calls run to completion one at a time, so there is nothing to cancel.
    }

    private func respond(_ method: String, params: [String: JSONValue]) -> Result<JSONValue, Failure> {
        switch method {
        case "ping": return .success([:])
        case "initialize": return initialize(params)
        case "tools/list", "tools/call":
            guard negotiatedVersion != nil else {
                let message = "initialize 전에는 \(method)를 처리하지 않습니다."
                if method == "tools/call", let name = params["name"]?.string { tools.rejected(String(name.prefix(64)), reason: message) }
                return .failure(Failure(code: .invalidRequest, message: message))
            }
            return method == "tools/list" ? .success(["tools": .array(tools.definitions.map(\.listing))]) : call(params)
        default:
            return .failure(Failure(code: .methodNotFound, message: "지원하지 않는 메서드입니다: \(String(method.prefix(64)))"))
        }
    }

    private func initialize(_ params: [String: JSONValue]) -> Result<JSONValue, Failure> {
        guard negotiatedVersion == nil else { return .failure(Failure(code: .invalidRequest, message: "이미 초기화된 세션입니다.")) }
        guard let requested = params["protocolVersion"]?.string, !requested.isEmpty else { return .failure(Failure(code: .invalidParams, message: "protocolVersion이 필요합니다.")) }
        let chosen = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
        negotiatedVersion = chosen
        clientName = params["clientInfo"]?["name"]?.string.map { String($0.prefix(128)) }
        return .success(["protocolVersion": .string(chosen),
                         "capabilities": ["tools": ["listChanged": false]],
                         "serverInfo": ["name": .string(Self.serverName), "title": "Launch Board", "version": .string(version)],
                         "instructions": .string(instructions)])
    }

    private func call(_ params: [String: JSONValue]) -> Result<JSONValue, Failure> {
        guard let name = params["name"]?.string else { return .failure(Failure(code: .invalidParams, message: "도구 이름(name)이 필요합니다.")) }
        let arguments: [String: JSONValue]
        switch params["arguments"] {
        case nil, .null?: arguments = [:]
        case let .object(value)?: arguments = value
        default:
            tools.rejected(String(name.prefix(64)), reason: "arguments가 객체가 아닙니다.")
            return .failure(Failure(code: .invalidParams, message: "arguments는 객체여야 합니다."))
        }
        guard let result = tools.call(name, arguments: arguments) else { return .failure(Failure(code: .invalidParams, message: "알 수 없는 도구입니다: \(String(name.prefix(64)))")) }
        // Compact: the same data as structuredContent, without the whitespace of pretty printing (lists can be large).
        let json = String(decoding: result.data.serialized(), as: UTF8.self)
        var payload: [String: JSONValue] = ["content": [["type": "text", "text": .string(result.summary)], ["type": "text", "text": .string(json)]],
                                            "isError": .bool(result.isError)]
        // structuredContent exists from 2025-06-18; older revisions read the JSON text block above.
        if supportsStructuredContent, case .object = result.data { payload["structuredContent"] = result.data }
        return .success(.object(payload))
    }

    var supportsStructuredContent: Bool { negotiatedVersion.map { $0 >= "2025-06-18" } ?? false }

    static func validID(_ id: JSONValue) -> Bool {
        switch id {
        case let .string(text): return text.utf8.count <= 256
        case .int: return true
        default: return false
        }
    }
    static func encode(_ value: JSONValue) -> Data { value.serialized() }
    static func error(id: JSONValue, _ code: ErrorCode, _ message: String) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "error": ["code": .int(code.rawValue), "message": .string(message)]])
    }
}

/// Newline-delimited stdio loop. stdout carries protocol messages only; diagnostics go to stderr.
/// An oversized line is discarded up to its newline and answered with one error, so the stream stays in sync.
public enum MCPStdio {
    public static func run(server: MCPServer, input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) -> Int32 {
        var buffer = Data()
        var discarding = false
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let tooLarge = MCPServer.error(id: .null, .invalidRequest, "메시지가 \(MCPServer.maxMessageBytes)바이트 상한을 넘었습니다.")
        /// Handles one complete line; false when the client has gone.
        func finish(_ line: Data) -> Bool {
            guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { return true }
            guard let response = server.handle(line) else { return true }
            return write(response, to: output)
        }
        while true {
            let count = read(input, &chunk, chunk.count)
            if count < 0 { if errno == EINTR { continue }; return 1 }
            if count == 0 { break }
            // Each byte is scanned once: newlines are searched in the new chunk only, never in the accumulated buffer.
            var offset = 0
            while offset < count {
                let newline = chunk[offset..<count].firstIndex(of: 0x0A)
                let end = newline ?? count
                if !discarding {
                    if buffer.count + (end - offset) > MCPServer.maxMessageBytes {
                        buffer.removeAll(keepingCapacity: true)
                        if !write(tooLarge, to: output) { return 0 }
                        discarding = newline == nil
                    } else {
                        buffer.append(contentsOf: chunk[offset..<end])
                        if newline != nil {
                            if !finish(buffer) { return 0 }
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                } else if newline != nil {
                    discarding = false
                }
                offset = end + 1
            }
        }
        // A final line without a newline is still one message.
        if !discarding, !buffer.isEmpty { _ = finish(buffer) }
        return 0
    }
    /// False when the client closed its end (EPIPE): the session is over.
    static func write(_ message: Data, to fd: Int32) -> Bool {
        var bytes = message; bytes.append(0x0A)
        return bytes.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 { if errno == EINTR { continue }; return false }
                offset += written
            }
            return true
        }
    }
}
